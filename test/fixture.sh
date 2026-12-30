# shellcheck shell=bash
# Fixtures: a temp HOME with Xcode-shaped DerivedData, a wt cache/registry, a fake xcrun.
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$1" = "$2" ] || fail "${3:-assert_eq}: [$1] != [$2]"; }
assert_contains() { case "$1" in *"$2"*) ;; *) fail "${3:-assert_contains}: [$1] does not contain [$2]" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) fail "${3:-assert_not_contains}: [$1] contains [$2]" ;; esac; }
exists() { [ -e "$1" ] || fail "${2:-missing}: $1"; }
gone() { [ ! -e "$1" ] || fail "${2:-still there}: $1"; }

setup() {
  export HOME="$T/home"
  DD="$HOME/Library/Developer/Xcode/DerivedData"
  WTC="$HOME/Library/Developer/Xcode/WorktreeCache"
  FAKE="$T/fake"; export FAKE_SIMS="$FAKE/sims"
  mkdir -p "$DD" "$WTC/worktrees" "$WTC/sims" "$FAKE" "$T/tmp" "$T/wts"
  : > "$FAKE_SIMS"
  cat > "$FAKE/xcrun" <<'SH'
#!/bin/bash
# fake xcrun: `simctl list devices`, `simctl delete <udid>`; devices in $FAKE_SIMS as udid|name|state
[ "$1" = simctl ] || exit 1; shift
echo "simctl $*" >> "$FAKE_SIMS.calls"
[ -n "${FAKE_SIMCTL_FAIL:-}" ] && exit 1
case "$1" in
  list) echo "== Devices =="; echo "-- iOS 26.0 --"
        while IFS='|' read -r u n s; do [ -n "$u" ] && echo "    $n ($u) ($s) "; done < "$FAKE_SIMS" ;;
  delete) grep -v "^$2|" "$FAKE_SIMS" > "$FAKE_SIMS.n"; mv "$FAKE_SIMS.n" "$FAKE_SIMS" ;;
esac
SH
  chmod +x "$FAKE/xcrun"
}

age() { find "$1" -exec touch -h -t "$(date -v-3d +%Y%m%d%H%M)" {} + ; }   # make a tree 3 days idle

mkdd() {  # name [owner-worktree] → Xcode-shaped DerivedData, 3 days idle
  local d="$DD/$1"
  mkdir -p "$d/Build/Products/Debug" "$d/Index.noindex/DataStore" "$d/Logs/Build" "$d/SourcePackages/checkouts/pkg"
  echo bin > "$d/Build/Products/Debug/app"; echo idx > "$d/Index.noindex/DataStore/x"
  echo src > "$d/SourcePackages/checkouts/pkg/a.swift"; echo plist > "$d/info.plist"
  [ -n "${2:-}" ] && printf '{"worktree": "%s", "golden": "%s", "pins_hash": "abc"}\n' "$2" "${3:-}" > "$d/.wt-owner"
  age "$d"; echo "$d"
}

mkwt() { mkdir -p "$T/wts/$1/Meesho.xcodeproj"; echo "$T/wts/$1"; }   # a worktree folder

register_wt() {  # path dd → registry entry like wt writes it
  local f; f="$WTC/worktrees/$(printf '%s' "$1" | shasum | cut -c1-40).json"
  printf '{"path": "%s", "name": "%s", "dd": "%s"}\n' "$1" "$(basename "$1")" "$2" > "$f"; echo "$f"
}

add_sim() {  # udid name state [registered-worktree]
  echo "$1|$2|$3" >> "$FAKE_SIMS"
  [ -n "${4:-}" ] && printf '{"worktree": "%s", "name": "%s"}\n' "$4" "$2" > "$WTC/sims/$1.json"
  return 0
}

mkgolden() {  # hash → golden dir, 30 days old
  local g="$WTC/spm/17A400/$1"
  mkdir -p "$g/SourcePackages/checkouts/pkg"; echo src > "$g/SourcePackages/checkouts/pkg/a.swift"
  echo '{"pins_hash": "'"$1"'"}' > "$g/golden.json"
  find "$g" -exec touch -h -t "$(date -v-30d +%Y%m%d%H%M)" {} +; echo "$g"
}

sweep_run() {  # args… → runs the sweep against the temp HOME; log in $SWEEP_OUT
  SWEEP_OUT=$(HOME="$HOME" XDS_TMP_ROOT="$T/tmp" XDS_XCRUN="$FAKE/xcrun" \
    bash "$ROOT/bin/xcode-dd-sweep.sh" --hours 12 --grace 5 "$@" 2>&1)
}
