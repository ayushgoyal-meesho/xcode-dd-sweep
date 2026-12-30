#!/bin/bash
# xcode-dd-sweep.sh — reclaim stale Xcode/agent build output without touching live builds.
#
# Dry-run by default. Pass --apply to delete.
#   xcode-dd-sweep.sh                        # report only
#   xcode-dd-sweep.sh --apply --hours 12     # delete dirs idle >12h
#   xcode-dd-sweep.sh --apply --lsp-cap 30   # also sweep idle per-project LSP indexes
#   xcode-dd-sweep.sh --apply --mcp          # also sweep idle XcodeBuildMCP workspaces
#   xcode-dd-sweep.sh --apply --repos ~/Documents   # also sweep git-ignored Xcode build
#                                            #   dirs (build/, DerivedData/, dd-*) in checkouts
#   xcode-dd-sweep.sh --apply --floor 40 --notify   # macOS alert when still under floor
#   xcode-dd-sweep.sh --apply --floor 40 --only-when-low   # do nothing unless under floor
#   xcode-dd-sweep.sh --apply --no-wt        # ignore wt (worktree tool) markers, see below
#   xcode-dd-sweep.sh --apply --golden-days 30   # keep unused wt package caches longer
#   xcode-dd-sweep.sh --apply --floor 40 --sim-idle 12 --keep-sim 'Signoff*'
#                                            # under the floor, also erase simulators
#                                            #   unused for 12h (never 'Signoff*' ones)
#
# Threshold is HOURS, not days: this workload creates 8-16G DerivedData dirs
# several times a day, so a 2-day threshold never fires before the disk fills.
#
# Guards (any one spares a directory):
#   1. a running process's command line mentions the path
#   2. a file inside was modified within GRACE minutes
#   3. lsof reports an open handle under it
# Guard 1 exists because deleting DerivedData under a live build wedges it:
# an interrupted SPM xcframework unzip hangs indefinitely on the vanished path.
# Guard 3 is the one that does most of the real work -- Xcode does not put the
# DerivedData path in its argv, so only lsof reveals the open workspace.
#
# wt (one-command iOS worktrees) awareness, on unless --no-wt:
#   - DerivedData with a .wt-owner marker whose worktree still exists is trimmed, not
#     deleted: SourcePackages (an APFS clone wt seeded) survives, so the next build
#     needs no package resolve. A trimmed folder is not picked again.
#   - Worktrees removed without `wt rm` (Claude ExitWorktree, git worktree remove):
#     their DerivedData and shut-down "WT " simulators are deleted, the entry dropped.
#   - Package caches in WorktreeCache/spm that no live worktree uses are deleted once
#     unused for --golden-days (14). Nothing wt didn't register is touched.
#
# Simulators:
#   - Every run: a runaway Wallet log (Library/Finance/*.db-wal over 1G) in a shut-down
#     simulator is deleted; one over 5G in a booted simulator is reported.
#   - Under the floor, with --sim-idle H: simulators with no app activity for H hours
#     are shut down and erased, oldest first, after build output. Erase keeps the
#     device (name, UDID) but wipes its apps, logins and data. --keep-sim NAME (glob,
#     repeatable) protects one; so does any running process that names it.

set -uo pipefail

HOURS=12
GRACE=30
LSP_CAP=0                     # GiB; 0 disables LSP handling
LSP_DIR="$HOME/.meesho-lsp-derivedData"
MCP=0                         # 1 enables XcodeBuildMCP workspace sweeping
MCP_DIR="$HOME/Library/Developer/XcodeBuildMCP/workspaces"
XCTEST=0                      # 1 enables XCTest simulator-clone sweeping
XCTEST_DIR="$HOME/Library/Developer/XCTestDevices"
SCRATCH_HOURS=0               # hours; 0 disables Claude session-scratch sweeping
SCRATCH_ROOT="/private/tmp/claude-$(id -u)"
REPO_ROOTS=()                 # --repos DIR (repeatable): scan git checkouts for build dirs
FLOOR=0                       # GiB free below which pressure mode engages; 0 disables
TARGET_MARGIN=15              # GiB of headroom pressure mode tries to restore
ONLY_WHEN_LOW=0               # 1 = exit without doing anything unless free < FLOOR
NOTIFY=0                      # 1 raises a macOS notification when a sweep can't restore the floor
NOTIFY_GAP=21600              # seconds between repeat alerts while under the floor (6h)
CRIT=10                       # GiB; below this, repeat alerts hourly instead
APPLY=0
QUIET=0
LOG="$HOME/Library/Logs/xcode-dd-sweep.log"
LOW_STATE="$HOME/Library/Logs/xcode-dd-sweep.lowcount"   # epoch of the last alert
LOCK="$HOME/Library/Logs/xcode-dd-sweep.lock"
TMP_ROOT="${XDS_TMP_ROOT:-/private/tmp}"   # overridable for tests only
XCRUN="${XDS_XCRUN:-xcrun}"
WT=1                          # 0 (--no-wt) ignores wt markers and registry
WT_CACHE="${WT_CACHE:-$HOME/Library/Developer/Xcode/WorktreeCache}"
GOLDEN_DAYS=14
SIM_DIR="${XDS_SIM_DIR:-$HOME/Library/Developer/CoreSimulator/Devices}"
FIN_DEL_GIB=1                 # Finance WAL in a shut-down simulator above this is deleted
FIN_WARN_GIB=5                # ... and in a booted one above this is reported
SIM_IDLE=0                    # hours; >0 lets pressure mode erase simulators idle this long
SIM_MIN_GIB=1                 # simulators smaller than this aren't worth erasing
KEEP_SIMS=()                  # --keep-sim NAME (repeatable, shell glob): never erased

while [ $# -gt 0 ]; do
  case "$1" in
    --apply)    APPLY=1; shift ;;
    --hours)    HOURS="${2:?--hours needs a value}"; shift 2 ;;
    --days)     HOURS=$(( ${2:?--days needs a value} * 24 )); shift 2 ;;
    --grace)    GRACE="${2:?--grace needs a value}"; shift 2 ;;
    --lsp-cap)  LSP_CAP="${2:?--lsp-cap needs a value}"; shift 2 ;;
    --mcp)      MCP=1; shift ;;
    --xctest)   XCTEST=1; shift ;;
    --scratch)  SCRATCH_HOURS="${2:?--scratch needs a value}"; shift 2 ;;
    --repos)    REPO_ROOTS+=("${2:?--repos needs a directory}"); shift 2 ;;
    --floor)    FLOOR="${2:?--floor needs a value}"; shift 2 ;;
    --only-when-low) ONLY_WHEN_LOW=1; shift ;;
    --notify)   NOTIFY=1; shift ;;
    --quiet)    QUIET=1; shift ;;
    --no-wt)    WT=0; shift ;;
    --golden-days) GOLDEN_DAYS="${2:?--golden-days needs a value}"; shift 2 ;;
    --sim-idle) SIM_IDLE="${2:?--sim-idle needs hours}"; shift 2 ;;
    --keep-sim) KEEP_SIMS+=("${2:?--keep-sim needs a simulator name}"); shift 2 ;;
    -h|--help)  sed -n "2,$(( $(grep -n '^set -uo pipefail' "$0" | cut -d: -f1) - 2 ))p" "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$(dirname "$LOG")"
say() { [ "$QUIET" -eq 1 ] || printf '%s\n' "$*"; printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }
free_kb()  { [ -n "${XDS_FREE_KB:-}" ] && { echo "$XDS_FREE_KB"; return; }; df -k /System/Volumes/Data | tail -1 | awk '{print $4}'; }
free_gib() { echo $(( $(free_kb) / 1048576 )); }

if [ "$ONLY_WHEN_LOW" -eq 1 ]; then
  [ "$FLOOR" -gt 0 ] || { echo "--only-when-low needs --floor" >&2; exit 2; }
  # The frequent low-space check: stay silent (no log line) while there's room.
  [ "$(free_gib)" -lt "$FLOOR" ] || exit 0
fi

# One sweep at a time: the 15-minute low-space check and the 3-hourly run can
# coincide, and a pressure sweep can take 15+ minutes. A lock older than 2h is
# left over from a killed run.
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then
    rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# Snapshot once, up front, excluding this shell and its children. Capturing this
# per-directory would self-match: our own du/find/lsof carry the path in argv.
PROCS=$(ps -Ao pid=,ppid=,command= | awk -v s=$$ '$1!=s && $2!=s')

freed_kb=0; del_count=0; skip_count=0

is_live() {
  local d="$1"
  printf '%s' "$PROCS" | grep -Fq -- "$d" && { echo "process references it"; return 0; }
  [ -n "$(find "$d" -mmin "-$GRACE" -print -quit 2>/dev/null)" ] \
    && { echo "modified within ${GRACE}m"; return 0; }
  if command -v lsof >/dev/null 2>&1; then
    [ -n "$(lsof -w +D "$d" 2>/dev/null </dev/null | sed -n '2p')" ] \
      && { echo "open file handle"; return 0; }
  fi
  return 1
}

# Pretty name for the log: repo/build and session/scratchpad/dd are ambiguous on
# their own ("build" x3), so keep the parent for those.
label() {
  local r
  for r in ${REPO_ROOTS[@]+"${REPO_ROOTS[@]}"}; do
    case "$1" in "${r%/}"/*) echo "${1#"${r%/}"/}"; return ;; esac
  done
  case "$1" in
    "$WT_CACHE"/*) echo "${1#"$WT_CACHE"/}" ;;
    */scratchpad/*|*/build|*/DerivedData|*/.derivedData) echo "$(basename "$(dirname "$1")")/$(basename "$1")" ;;
    *) basename "$1" ;;
  esac
}

# --- wt markers ---------------------------------------------------------------------------
jget() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }   # json file, key → value
# present | away (on a volume that isn't mounted) | gone
wt_where() {
  [ -e "$1" ] && { echo present; return; }
  case "$1" in
    /Volumes/*/*) local v; v="/Volumes/$(printf '%s' "${1#/Volumes/}" | cut -d/ -f1)"
                  [ -d "$v" ] || { echo away; return; } ;;
  esac
  echo gone
}
# DerivedData wt seeded for a worktree that still exists: trim it, keep its packages.
wt_keep() {
  [ "$WT" -eq 1 ] && [ -f "$1/.wt-owner" ] || return 1
  local w; w=$(jget "$1/.wt-owner" worktree)
  [ -n "$w" ] && [ "$(wt_where "$w")" != gone ]
}
# Nothing left to reclaim in a kept folder (already trimmed, or freshly seeded).
wt_trimmed() {
  local e
  for e in "$1"/* "$1"/.[!.]*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    case "${e##*/}" in SourcePackages|.wt-owner|info.plist) ;; *) return 1 ;; esac
  done
  return 0
}
wt_skip() { wt_keep "$1" && wt_trimmed "$1"; }
trim_dd() {
  local e rc=0
  for e in "$1"/* "$1"/.[!.]*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    case "${e##*/}" in SourcePackages|.wt-owner|info.plist) ;; *) rm -rf "$e" 2>/dev/null || rc=1 ;; esac
  done
  return $rc
}

remove_dir() {
  local d="$1"
  if wt_keep "$d"; then trim_dd "$d"; return; fi
  # XCTest clones are registered in the device set; let simctl drop the entry too.
  if [ "$(dirname "$d")" = "$XCTEST_DIR" ]; then
    xcrun simctl --set "$XCTEST_DIR" delete "$(basename "$d")" >/dev/null 2>&1 && return 0
  fi
  rm -rf "$d" 2>/dev/null
}

sweep() {  # dir [note for the log]
  local d="$1" note="${2:+  — $2}" reason kb spkb human verb="DEL  " kept=""
  [ -d "$d" ] || return
  # Size first: du walks an 8-16G tree for seconds, and a build that starts in that
  # window must still be caught by is_live's mtime/lsof checks (PROCS is a snapshot
  # from startup), so nothing may sit between them and rm.
  kb=$(du -sk "$d" 2>/dev/null | cut -f1); kb=${kb:-0}
  if wt_keep "$d"; then
    verb="TRIM "; kept=", kept SourcePackages"
    spkb=$(du -sk "$d/SourcePackages" 2>/dev/null | cut -f1); kb=$(( kb - ${spkb:-0} ))
  fi
  human=$(awk -v k="$kb" 'BEGIN { if (k >= 1048576) printf "%.1fG", k/1048576; else printf "%dM", k/1024 }')
  if reason=$(is_live "$d"); then
    say "SKIP  $(label "$d")  — $reason"; skip_count=$((skip_count+1)); return
  fi
  if [ "$APPLY" -eq 1 ]; then
    if remove_dir "$d"; then
      say "$verb $(label "$d")  ($human$kept)$note"; freed_kb=$((freed_kb+kb)); del_count=$((del_count+1))
    else
      say "FAIL  $(label "$d")  — delete failed (permissions?), may be partly removed"; skip_count=$((skip_count+1))
    fi
  else
    if [ "$verb" = "TRIM " ]; then verb="WOULD TRIM "; else verb="WOULD"; fi
    say "$verb $(label "$d")  ($human$kept)$note"; freed_kb=$((freed_kb+kb)); del_count=$((del_count+1))
  fi
}

# Idle by newest file, never the dir's own mtime: a dir's mtime only moves when a
# direct child is added or removed, so it stays old while files deeper down churn
# (a Claude session open for days keeps its session-dir mtime from day one).
# Dirs count too, so a just-created dir with no files yet is not idle.
stale() { [ -z "$(find "$1" -mmin "-$2" -print -quit 2>/dev/null)" ]; }
# Last activity inside a dir, for oldest-first ordering. Dirs only: a build that
# writes or replaces a file bumps its parent dir, and stat-ing every file of a 16G
# DerivedData tree would make pressure mode crawl.
last_active() { find "$1" -type d -exec stat -f '%m' {} + 2>/dev/null | sort -n | tail -1; }

# An Xcode derived-data tree, whatever it is named: xcodebuild -derivedDataPath X
# always creates X/Build or X/Index.noindex. Checking the shape (not the name)
# keeps us off unrelated build/ dirs (Gradle, JS bundles, ...).
is_xcode_dd() { [ -d "$1/Build/Products" ] || [ -d "$1/Build/Intermediates.noindex" ] || [ -d "$1/Index.noindex" ]; }

# The Xcode tree(s) in a build dir: the dir itself, or ones nested up to two levels
# down (build/DerivedData, build/<task>/DerivedData). Only those subtrees are
# returned, so anything else kept beside them (traces, logs, CSVs) survives. 16G
# sat unswept in three checkouts laid out like this.
xcode_dirs_within() {
  local d="$1" s t
  [ -L "$d" ] && return 0
  is_xcode_dd "$d" && { printf '%s\n' "$d"; return; }
  for s in "$d"/*/; do
    s=${s%/}; [ -d "$s" ] && [ ! -L "$s" ] || continue
    if is_xcode_dd "$s"; then printf '%s\n' "$s"; continue; fi
    for t in "$s"/*/; do
      t=${t%/}; [ -d "$t" ] && [ ! -L "$t" ] && is_xcode_dd "$t" && printf '%s\n' "$t"
    done
  done
  return 0
}

# Build dirs inside git checkouts (xcodebuild -derivedDataPath build). Three of these
# reached 56G unnoticed because nothing looked in ~/Documents. Only top-level dirs of
# a checkout, only if git ignores them and tracks nothing inside, and only the
# Xcode-shaped trees in them.
repo_build_dirs() {
  local root repo d name
  for root in ${REPO_ROOTS[@]+"${REPO_ROOTS[@]}"}; do
    [ -d "$root" ] || continue
    while IFS= read -r g; do
      repo=$(dirname "$g")
      for d in "$repo"/*/ "$repo"/.derivedData/; do
        # A symlinked build dir points outside the checkout: never follow it.
        d=${d%/}; [ -d "$d" ] && [ ! -L "$d" ] || continue
        name=$(basename "$d")
        case "$name" in
          build|Build|DerivedData|derivedData|.derivedData|dd|dd-*|*-dd|*-derived-data|*-DerivedData) ;;
          *) continue ;;
        esac
        git -C "$repo" check-ignore -q "$name" 2>/dev/null || continue
        [ -z "$(git -C "$repo" ls-files -- "$name" 2>/dev/null | head -1)" ] || continue
        xcode_dirs_within "$d"
      done
    done < <(find "$root" -maxdepth 3 -name .git -prune -print 2>/dev/null)
  done
}

# Build dirs inside Claude Code session scratchpads. A session that stays open for
# days keeps its scratch "live" as a whole, while a 7G dd-* build inside it sits idle.
scratch_build_dirs() {
  [ -d "$SCRATCH_ROOT" ] || return
  while IFS= read -r d; do
    is_xcode_dd "$d" && printf '%s\n' "$d"
  done < <(find "$SCRATCH_ROOT" -mindepth 4 -maxdepth 4 -type d -path '*/scratchpad/*' 2>/dev/null)
}

MINS=$((HOURS*60))
start_kb=$(free_kb)
say "=== sweep start (mode=$([ $APPLY -eq 1 ] && echo apply || echo dry-run)$([ $ONLY_WHEN_LOW -eq 1 ] && echo ',only-when-low'), idle>${HOURS}h, grace=${GRACE}m, lsp-cap=${LSP_CAP}GiB, mcp=${MCP}, xctest=${XCTEST}, scratch=${SCRATCH_HOURS}h, repos=${#REPO_ROOTS[@]}, floor=${FLOOR}GiB) ==="
say "free before: $(df -h /System/Volumes/Data | tail -1 | awk '{print $4}')"

DD="$HOME/Library/Developer/Xcode/DerivedData"

# wt orphans: registered worktrees whose folder is gone (removed by Claude's
# ExitWorktree or git worktree remove, which bypass `wt rm`). Delete the DerivedData
# that names the worktree in .wt-owner (liveness guards apply, the idle threshold does
# not) and its shut-down "WT " simulators; drop the entry once nothing is left. A
# worktree on a volume that isn't mounted is away, not gone: left alone.
ORPHAN_DONE=""
wt_orphans() {
  local r p d dds seen s u line name state left sims_out="" sims_ok=0
  if ls "$WT_CACHE"/sims/*.json >/dev/null 2>&1; then
    sims_out=$("$XCRUN" simctl list devices 2>/dev/null) && printf '%s' "$sims_out" | grep -q '== Devices ==' && sims_ok=1
  fi
  for r in "$WT_CACHE"/worktrees/*.json; do
    [ -f "$r" ] || continue
    p=$(jget "$r" path); [ -n "$p" ] || continue
    case "$(wt_where "$p")" in
      present) continue ;;
      away) say "SKIP  wt $(basename "$p")  — on a volume that isn't mounted"; continue ;;
    esac
    left=0; seen=""
    dds=$(jget "$r" dd; find "$DD" -mindepth 2 -maxdepth 2 -name .wt-owner 2>/dev/null | sed 's#/\.wt-owner$##')
    while IFS= read -r d; do
      [ -n "$d" ] && [ -f "$d/.wt-owner" ] || continue
      case "$seen" in *"|$d|"*) continue ;; esac; seen="$seen|$d|"
      [ "$(jget "$d/.wt-owner" worktree)" = "$p" ] || continue
      sweep "$d" "worktree gone"
      ORPHAN_DONE="$ORPHAN_DONE|$d|"
      [ -e "$d" ] && left=1
    done <<< "$dds"
    for s in "$WT_CACHE"/sims/*.json; do
      [ -f "$s" ] && [ "$(jget "$s" worktree)" = "$p" ] || continue
      u=$(basename "$s" .json)
      [ "$sims_ok" -eq 1 ] || { say "SKIP  sim $u  — simctl unavailable"; left=1; continue; }
      line=$(printf '%s\n' "$sims_out" | grep -F "($u)" | head -1)
      if [ -z "$line" ]; then                       # already deleted by hand
        if [ "$APPLY" -eq 1 ]; then rm -f "$s"; else left=1; fi; continue
      fi
      name=$(printf '%s' "$line" | sed -E "s/^[[:space:]]*(.*) \($u\).*/\1/")
      state=$(printf '%s' "$line" | sed -E "s/.*\($u\) \(([^)]*)\).*/\1/")
      case "$name" in
        "WT "*) ;;
        *) say "KEEP  sim $name  — not a wt simulator; forgetting it"   # wt never deletes those
           if [ "$APPLY" -eq 1 ]; then rm -f "$s"; else left=1; fi; continue ;;
      esac
      if [ "$state" != Shutdown ]; then
        say "SKIP  sim $name  — $state"; skip_count=$((skip_count+1)); left=1; continue
      fi
      if [ "$APPLY" -eq 1 ]; then
        if "$XCRUN" simctl delete "$u" >/dev/null 2>&1; then rm -f "$s"; say "DEL   sim $name  — worktree gone"
        else say "FAIL  sim $name  — simctl delete failed"; left=1; fi
      else
        say "WOULD sim $name  — worktree gone"; left=1
      fi
    done
    if [ "$left" -eq 0 ] && [ "$APPLY" -eq 1 ]; then
      rm -f "$r"; say "DROP  wt $(basename "$p")  — worktree gone"
    fi
  done
}
[ "$WT" -eq 1 ] && [ -d "$WT_CACHE/worktrees" ] && wt_orphans

if [ -d "$DD" ]; then
  while IFS= read -r d; do
    case "$(basename "$d")" in
      Unsaved_Xcode_Document_*|*.noindex) continue ;;
    esac
    case "$ORPHAN_DONE" in *"|$d|"*) continue ;; esac
    wt_skip "$d" && continue
    stale "$d" "$MINS" && sweep "$d"
  done < <(find "$DD" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
fi

# wt package caches (WorktreeCache/spm/<xcode build>/<pins hash>). One that a live
# worktree's .wt-owner names is never deleted. Others go once unused for GOLDEN_DAYS:
# wt touches .last-used on every seed (golden.json's mtime is creation, for older ones).
# A cache being built has a <hash>.lock beside it.
wt_goldens() {
  local used o w g ref
  used=$( { find "$DD" -mindepth 2 -maxdepth 2 -name .wt-owner 2>/dev/null
            for o in "$WT_CACHE"/worktrees/*.json; do [ -f "$o" ] && printf '%s/.wt-owner\n' "$(jget "$o" dd)"; done
          } | while IFS= read -r o; do
            [ -f "$o" ] || continue
            w=$(jget "$o" worktree); [ -n "$w" ] && [ -d "$w" ] && jget "$o" golden && echo
          done)
  for g in "$WT_CACHE"/spm/*/*/; do
    g=${g%/}; [ -f "$g/golden.json" ] && [ ! -L "$g" ] || continue
    case "$g" in *.tmp.*|*.lock) continue ;; esac
    [ -e "$g.lock" ] && { say "SKIP  $(label "$g")  — being built"; continue; }
    printf '%s\n' "$used" | grep -Fqx -- "$g" && continue
    ref="$g/.last-used"; [ -e "$ref" ] || ref="$g/golden.json"
    [ -n "$(find "$ref" -mtime "-$GOLDEN_DAYS" -print 2>/dev/null)" ] && continue
    sweep "$g" "no live worktree uses it, unused ${GOLDEN_DAYS}d+"
  done
  [ "$APPLY" -eq 1 ] && rmdir "$WT_CACHE"/spm/* 2>/dev/null
  return 0
}
[ "$WT" -eq 1 ] && [ -d "$WT_CACHE/spm" ] && wt_goldens

# Per-task DerivedData from agent runs. Both suffix (foo-dd) and prefix (dd-foo)
# naming appear in practice, plus assorted -derived-data spellings. /private/tmp is
# shared, so a matching name is not enough: the dir must have Xcode's layout.
tmp_dd_dirs() {
  local d
  while IFS= read -r d; do
    is_xcode_dd "$d" && printf '%s\n' "$d"
  done < <(find "$TMP_ROOT" -mindepth 1 -maxdepth 1 -type d \
    \( -name '*-dd' -o -name 'dd-*' -o -name '*-derived-data' \
       -o -name '*-derivedData' -o -name '*derived-data*' \
       -o -name 'DerivedData-*' -o -name '*-DerivedData' \) "$@" 2>/dev/null)
}
while IFS= read -r d; do stale "$d" "$MINS" && sweep "$d"; done < <(tmp_dd_dirs)

# LSP index: one subdir per project (8-20G each). Treating the whole dir as one unit
# never fired -- the active project kept it live while an idle 20G sibling sat there.
# Sweep each project index once idle past HOURS; if the total is still over the cap,
# also sweep idle-past-GRACE ones oldest-first. Deleting forces a cold re-index.
lsp_gib() { echo $(( $(du -sk "$LSP_DIR" 2>/dev/null | cut -f1) / 1048576 )); }
if [ "$LSP_CAP" -gt 0 ] && [ -d "$LSP_DIR" ]; then
  while IFS= read -r d; do
    stale "$d" "$MINS" && sweep "$d"
  done < <(find "$LSP_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
  if [ "$(lsp_gib)" -ge "$LSP_CAP" ]; then
    say "LSP index at $(lsp_gib)GiB (cap ${LSP_CAP}) — sweeping idle projects oldest-first"
    while IFS= read -r line; do
      d=${line#* }
      [ "$(lsp_gib)" -lt "$LSP_CAP" ] && break
      sweep "$d"
    done < <(find "$LSP_DIR" -mindepth 1 -maxdepth 1 -type d -exec stat -f '%m %N' {} + 2>/dev/null | sort -n)
  fi
  say "LSP index at $(lsp_gib)GiB"
fi

# XcodeBuildMCP workspaces: per-project build trees the MCP server never reaps
# (two reached 19-22G within days). Each is recreated on the next MCP build.
if [ "$MCP" -eq 1 ] && [ -d "$MCP_DIR" ]; then
  while IFS= read -r d; do
    stale "$d" "$MINS" && sweep "$d"
  done < <(find "$MCP_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
fi

# Xcode build dirs inside git checkouts, idle past HOURS.
while IFS= read -r d; do
  stale "$d" "$MINS" && sweep "$d"
done < <(repo_build_dirs)

# XCTest simulator clones. XCTest spawns a fresh clone per test run and never
# reaps them; seven had accumulated to a nominal 28G. They are APFS clones of the
# base runtime, so du overstates the real reclaim. A clone deleted under a live
# run takes the run down with it, so skip everything while a test is running.
# Otherwise skip only clones that are themselves booted -- the old rule ("any
# simulator booted anywhere") was nearly always true and let 27G pile up.
# Match on comm= anchored to the binary name, NOT a substring of the full command:
# 'xcodebuildmcp' (an always-running MCP server) contains 'xcodebuild', and a
# substring match on it kept this guard permanently tripped.
if [ "$XCTEST" -eq 1 ] && [ -d "$XCTEST_DIR" ]; then
  if ps -Ao comm= | grep -Eiq '(^|/)(xcodebuild|xctest)$'; then
    say "XCTestDevices: test run in progress — skipping all clones"
  else
    booted=$(xcrun simctl --set "$XCTEST_DIR" list devices booted 2>/dev/null \
               | grep -Eo '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}')
    while IFS= read -r d; do
      if [ -n "$booted" ] && printf '%s\n' "$booted" | grep -Fqx "$(basename "$d")"; then
        say "SKIP  $(basename "$d")  — clone is booted"; skip_count=$((skip_count+1)); continue
      fi
      stale "$d" "$MINS" && sweep "$d"
    done < <(find "$XCTEST_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
  fi
fi

# Claude Code session scratch. Dirs for finished sessions are never cleaned up and
# two had reached 8G apiece. $CLAUDE_SESSION_ID (when exported) is the live session
# -- never sweep it, and the guards catch any other still-running session.
if [ "$SCRATCH_HOURS" -gt 0 ] && [ -d "$SCRATCH_ROOT" ]; then
  while IFS= read -r d; do
    case "$(basename "$d")" in "${CLAUDE_SESSION_ID:-__none__}") continue ;; esac
    stale "$d" "$((SCRATCH_HOURS*60))" && sweep "$d"
  done < <(find "$SCRATCH_ROOT" -mindepth 2 -maxdepth 2 -type d 2>/dev/null)
  # Build dirs inside sessions that are still open: same idle rule as DerivedData.
  while IFS= read -r d; do
    stale "$d" "$MINS" && sweep "$d"
  done < <(scratch_build_dirs)
fi

# --- simulators ------------------------------------------------------------------------
# "udid|state|name" for every simulator in the default device set (XCTest clones live in
# their own set and are handled above).
sim_rows() {
  "$XCRUN" simctl list devices 2>/dev/null </dev/null \
    | sed -nE 's/^[[:space:]]+(.+) \(([0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})\) \(([^)]+)\).*/\2|\3|\1/p'
}
kb_h() { awk -v k="$1" 'BEGIN { if (k >= 1048576) printf "%.1fG", k/1048576; else printf "%dM", k/1024 }'; }

# Runaway Wallet log. The iOS 26.0 simulator's financed daemon can stop checkpointing
# Library/Finance/finance_cloud.db-wal, which then grows for as long as the simulator
# is booted: 22G and 16G in two simulators on Dec 30, against 2-3M everywhere else,
# and nothing else on the disk looked big. In a shut-down simulator nothing has it
# open, so the WAL and its -shm go: SQLite falls back to the last checkpoint and all
# that is lost is the simulator's own Wallet data. A booted one can't be touched; it
# is reported here and in the low-space alert.
FIN_WARN=""
sim_finance() {
  local u state name w kb
  while IFS='|' read -r u state name; do
    for w in "$SIM_DIR/$u"/data/Library/Finance/*.db-wal; do
      [ -f "$w" ] || continue
      kb=$(du -sk "$w" 2>/dev/null | cut -f1); kb=${kb:-0}
      if [ "$state" = Shutdown ] && [ "$kb" -ge $((FIN_DEL_GIB*1048576)) ]; then
        if [ -n "$(lsof -w "$w" 2>/dev/null </dev/null | sed -n '2p')" ]; then
          say "SKIP  sim $name Wallet log ($(kb_h "$kb"))  — open file handle"; skip_count=$((skip_count+1)); continue
        fi
        if [ "$APPLY" -ne 1 ]; then
          say "WOULD sim $name Wallet log $(basename "$w") ($(kb_h "$kb"))"; freed_kb=$((freed_kb+kb)); del_count=$((del_count+1))
        elif rm -f "$w" "${w%-wal}-shm"; then
          say "DEL   sim $name Wallet log $(basename "$w") ($(kb_h "$kb"))  — runaway WAL"; freed_kb=$((freed_kb+kb)); del_count=$((del_count+1))
        else
          say "FAIL  sim $name Wallet log  — delete failed"; skip_count=$((skip_count+1))
        fi
      elif [ "$state" = Booted ] && [ "$kb" -ge $((FIN_WARN_GIB*1048576)) ]; then
        say "WARN  sim $name Wallet log $(basename "$w") at $(kb_h "$kb") and growing — shut the simulator down and the next sweep deletes it"
        FIN_WARN="$FIN_WARN $name ($(kb_h "$kb")),"
      fi
    done
  done < <(sim_rows)
}
[ -d "$SIM_DIR" ] && sim_finance

# Last use of a simulator: the newest change to its boot state (device.plist) or to an
# installed app's bundle, data or app-group container. The rest of a booted
# simulator's data dir is rewritten by system daemons all the time, so it says nothing.
sim_last_use() {
  local d="$SIM_DIR/$1"
  { stat -f %m "$d/device.plist" 2>/dev/null
    find "$d/data/Containers/Data/Application" -maxdepth 3 -exec stat -f %m {} + 2>/dev/null
    find "$d/data/Containers/Bundle/Application" "$d/data/Containers/Shared/AppGroup" \
      -maxdepth 2 -exec stat -f %m {} + 2>/dev/null
  } | sort -n | tail -1
}
sim_kept() {
  local k
  for k in ${KEEP_SIMS[@]+"${KEEP_SIMS[@]}"}; do
    # shellcheck disable=SC2254  # k is a glob on purpose
    case "$1" in $k) return 0 ;; esac
  done
  return 1
}
# A build, test or simctl call aimed at it (xcodebuild -destination id=<udid> or name=<name>).
sim_named() { printf '%s' "$PROCS" | grep -Fq -e "$1" -e "name=$2"; }
# "last|udid|state|name", oldest first, for simulators idle past SIM_IDLE hours.
idle_sims() {
  local now="$1" u state name last
  while IFS='|' read -r u state name; do
    case "$state" in Booted|Shutdown) ;; *) continue ;; esac
    sim_kept "$name" && continue
    last=$(sim_last_use "$u"); last=${last:-0}
    [ $((now - last)) -ge $((SIM_IDLE*3600)) ] && printf '%s|%s|%s|%s\n' "$last" "$u" "$state" "$name"
  done < <(sim_rows) | sort -n
}
erase_sim() {  # udid state name idle-hours
  local u="$1" state="$2" name="$3" h="$4" kb
  kb=$(du -sk "$SIM_DIR/$u/data" 2>/dev/null | cut -f1); kb=${kb:-0}
  [ "$kb" -ge $((SIM_MIN_GIB*1048576)) ] || return 0
  if sim_named "$u" "$name"; then
    say "SKIP  sim $name  — a running process names it"; skip_count=$((skip_count+1)); return 0
  fi
  if [ "$APPLY" -ne 1 ]; then
    say "WOULD erase sim $name ($(kb_h "$kb"))  — idle ${h}h, $state"; freed_kb=$((freed_kb+kb)); del_count=$((del_count+1)); return 0
  fi
  if [ "$state" = Booted ] && ! "$XCRUN" simctl shutdown "$u" </dev/null >/dev/null 2>&1; then
    say "FAIL  sim $name  — shutdown failed"; skip_count=$((skip_count+1)); return 0
  fi
  if "$XCRUN" simctl erase "$u" </dev/null >/dev/null 2>&1; then
    say "ERASE sim $name ($(kb_h "$kb"))  — idle ${h}h$([ "$state" = Booted ] && echo ', was booted: shut down first')"
    freed_kb=$((freed_kb+kb)); del_count=$((del_count+1))
  else
    say "FAIL  sim $name  — erase failed"; skip_count=$((skip_count+1))
  fi
}

# Pressure mode. The age threshold alone cannot keep up with this workload: it
# creates 11-16G DerivedData roots every couple of hours and runs six at once, so
# dirs that are idle but only 2-3h old are what actually fill the disk. When free
# space falls under the floor, sweep idle dirs oldest-first -- ignoring the age
# threshold but enforcing every liveness guard unchanged -- until headroom returns.
# Candidates span every build-output location above, not just DerivedData: on
# Nov 24 pressure mode ran out of DerivedData at 18G free while 70G of idle
# build dirs sat in checkouts and open Claude sessions.
pressure_candidates() {
  local roots=()
  [ -d "$DD" ] && roots+=("$DD")
  [ "$LSP_CAP" -gt 0 ] && [ -d "$LSP_DIR" ] && roots+=("$LSP_DIR")
  [ "$MCP" -eq 1 ] && [ -d "$MCP_DIR" ] && roots+=("$MCP_DIR")
  [ "${#roots[@]}" -gt 0 ] && find "${roots[@]}" -mindepth 1 -maxdepth 1 -type d -mmin "+$GRACE" 2>/dev/null
  tmp_dd_dirs -mmin "+$GRACE"
  repo_build_dirs
  [ "$SCRATCH_HOURS" -gt 0 ] && scratch_build_dirs
  return 0
}
if [ "$FLOOR" -gt 0 ] && [ "$(free_gib)" -lt "$FLOOR" ]; then
  target=$((FLOOR + TARGET_MARGIN))
  say "PRESSURE: $(free_gib)GiB free < floor ${FLOOR}GiB — sweeping idle dirs oldest-first toward ${target}GiB"
  while IFS= read -r line; do
    d=${line#* }
    [ "$(free_gib)" -ge "$target" ] && { say "PRESSURE: reached $(free_gib)GiB — stopping"; break; }
    case "$(basename "$d")" in Unsaved_Xcode_Document_*|*.noindex) continue ;; esac
    wt_skip "$d" && continue
    sweep "$d"
  done < <(pressure_candidates | while IFS= read -r p; do [ -d "$p" ] && printf '%s %s\n' "$(last_active "$p")" "$p"; done | sort -n)
  # Still short after build output: simulators nobody has used for SIM_IDLE hours,
  # least recently used first. Last, because they hold logins and app state.
  if [ "$SIM_IDLE" -gt 0 ] && [ -d "$SIM_DIR" ] && [ "$(free_gib)" -lt "$target" ]; then
    now=$(date +%s)
    while IFS='|' read -r last u state name; do
      [ "$(free_gib)" -ge "$target" ] && { say "PRESSURE: reached $(free_gib)GiB — stopping"; break; }
      erase_sim "$u" "$state" "$name" $(( (now - last) / 3600 ))
    done < <(idle_sims "$now")
  fi
  say "PRESSURE: ended at $(free_gib)GiB free"
fi

say "--- summary ---"
if [ "$APPLY" -eq 1 ]; then
  say "deleted $del_count dirs, reclaimed ~$((freed_kb/1048576))Gi, skipped $skip_count as live"
else
  say "would delete $del_count dirs, reclaiming ~$((freed_kb/1048576))Gi, skipping $skip_count as live"
fi
# du double-counts APFS clones and rounds per run; this is what the disk actually gained
# (anything else writing during the run counts against it).
say "free change: $(( ($(free_kb) - start_kb) / 1024 ))Mi"
say "free after:  $(df -h /System/Volumes/Data | tail -1 | awk '{print $4}')"

# Low-space alert. Fires as soon as a sweep ends still under the floor (it has done
# all it safely can, so a human is needed), then every 6h while it persists --
# hourly once under CRIT GiB. Nov 24 went from 20G to 119M between two runs.
if [ "$NOTIFY" -eq 1 ] && [ "$APPLY" -eq 1 ] && [ "$FLOOR" -gt 0 ]; then
  if [ "$(free_gib)" -lt "$FLOOR" ]; then
    now=$(date +%s)
    last=$(cat "$LOW_STATE" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
    gap=$NOTIFY_GAP; [ "$(free_gib)" -lt "$CRIT" ] && gap=3600
    if [ $((now - last)) -ge "$gap" ]; then
      msg="$(free_gib) GiB free (floor ${FLOOR}). Sweep freed ~$((freed_kb/1048576)) GiB; ${skip_count} dirs in use. Quit idle Xcode/Claude sessions or simulators."
      [ -n "$FIN_WARN" ] && msg="$msg Runaway Wallet log in booted simulator:${FIN_WARN%,}; shut it down."
      osascript -e "display notification \"$msg\" with title \"Disk space low\" subtitle \"xcode-dd-sweep\" sound name \"Basso\"" >/dev/null 2>&1
      say "NOTIFY: $msg"
      printf '%s\n' "$now" > "$LOW_STATE"
    fi
  else
    rm -f "$LOW_STATE"
  fi
fi
say "=== sweep end ==="
