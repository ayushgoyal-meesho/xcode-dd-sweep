# xcode-dd-sweep

Keeps an iOS dev Mac from filling up with Xcode / agent build output. Runs every
3 hours via launchd and deletes **idle, rebuildable** build directories:

| What | Where | When |
|---|---|---|
| Xcode DerivedData | `~/Library/Developer/Xcode/DerivedData/*` | idle > 12h |
| Agent build dirs | `/private/tmp/*-dd`, `*derived-data*`, … | idle > 12h |
| XcodeBuildMCP workspaces | `~/Library/Developer/XcodeBuildMCP/workspaces/*` | idle > 12h |
| LSP index (per project) | `~/.meesho-lsp-derivedData/*` | idle > 12h, or total > 30 GiB |
| Xcode build dirs in your checkouts | `build/`, `DerivedData/`, `dd-*` at the top of a git checkout (or Xcode output up to two levels inside, e.g. `build/<task>/DerivedData`) | idle > 12h, git-ignored, nothing tracked inside, Xcode-shaped |
| XCTest simulator clones | `~/Library/Developer/XCTestDevices/*` | idle > 12h, clone not booted, no test running |
| Runaway Wallet log in a simulator | `<simulator>/data/Library/Finance/*.db-wal` | over 1 GiB and the simulator is shut down |
| Claude Code session scratch | `/private/tmp/claude-<uid>/*/*` | idle > 48h |
| Build dirs inside open Claude sessions | `…/scratchpad/<dir>` that looks like DerivedData | idle > 12h |

Checkouts are found up to two levels below `~/Documents`, `~/Developer`, `~/Projects`,
`~/code` and `~/work` (whichever exist; change with `--repos DIR` / `--no-repos`).
A `build/` dir is only touched if it has Xcode's layout (`Build/Products`,
`Build/Intermediates.noindex` or `Index.noindex`), so Gradle/JS `build/` dirs are left alone.
When the Xcode output sits deeper (`build/<task>/DerivedData`), only that subfolder is
deleted; traces, logs and anything else beside it are kept.

**Idle** means nothing inside the folder (no file or subfolder) has changed for that long.

**Low-space mode:** when free space drops under 40 GiB it also sweeps dirs idle
for just 30 min, oldest first, from every location above, until ~55 GiB is free.
A second job checks free space **every 15 minutes** and runs this sweep only when
you're under the floor, so a burst of builds between the 3-hourly runs is caught
within minutes. Above the floor that check does nothing and logs nothing.

**Alerts:** a macOS notification as soon as a sweep can't get you back above the
floor (everything left is in use), then every 6h while it lasts — hourly under 10 GiB.

## Simulators

**Runaway Wallet log.** The iOS 26.0 simulator's Wallet daemon can stop folding its
log back into its database, so `Library/Finance/finance_cloud.db-wal` grows for as long
as the simulator is booted (22 GiB and 16 GiB in two simulators, where 2–3 MiB is
normal). Every sweep deletes one over 1 GiB in a shut-down simulator; only the
simulator's own Wallet data is lost. One over 5 GiB in a **booted** simulator can't be
touched, so it's logged as `WARN` and named in the low-space alert: shut that
simulator down and the next sweep clears it.

**Idle simulators, only when space is low.** If a low-space sweep is still short after
clearing build output, it **erases** simulators that no app has used for 12 hours
(`--sim-idle N` to change, `--no-sim-erase` to turn off), least recently used first,
until there's room again. A booted one is shut down first. Erasing keeps the simulator
(same name and ID, so anything pointing at it still works) but wipes its apps, logins
and data. Never erased: simulators you name with `--keep-sim` (a glob, repeatable, e.g.
`--keep-sim 'Signoff*'`), any simulator a running build or test points at, and ones
under 1 GiB. "Used" means its boot state changed or an installed app's files changed.

## Worktrees made with `wt`

`wt` (one-command iOS worktrees, planned as `Scripts/wt` in the iOS repo) gives each iOS worktree a DerivedData
whose `SourcePackages` is copied from a shared package cache, so it needs no package
resolve. It marks those folders with a `.wt-owner` file. The sweep reads that marker (turn
this off with `--no-wt`):

| What | When | What happens |
|---|---|---|
| DerivedData of a worktree that still exists | idle > 12h, or low space | **trimmed**: `Build/`, `Index.noindex`, `Logs` and the rest go; `SourcePackages` stays (it's an APFS clone, so it costs almost no disk). A trimmed folder isn't picked again. |
| DerivedData of a worktree that was removed without `wt rm` (Claude's `ExitWorktree`, `git worktree remove`) | next sweep, if not in use | deleted whole, along with that worktree's shut-down `WT …` simulators and its `wt` registry entry |
| Package cache `~/Library/Developer/Xcode/WorktreeCache/spm/<xcode>/<pins>` | unused for 14 days (`--golden-days N`) and no live worktree uses it | deleted |

A worktree on a volume that isn't mounted counts as away, not gone, so nothing of it is
deleted. Simulators, DerivedData and caches `wt` didn't register are never touched by
these rules.

## Never deletes anything in use

A directory is skipped if **any** of these is true:
1. a running process's command line mentions it,
2. a file inside changed in the last 30 minutes,
3. `lsof` shows an open file under it (this is how open Xcode workspaces are detected).

It never touches source code, git repos, simulators' app data, or caches outside the
tables above (the only simulators it deletes are shut-down `WT …` ones that `wt` registered
for a worktree that no longer exists). The one exception is a Claude Code session's scratch folder, which can
contain throwaway worktrees: it is removed whole once nothing in it has changed for 48h. Everything it deletes is regenerated by the next build —
the cost is a slower first build / re-index for that project.

## Install

```bash
gh repo clone ayushgoyal-meesho/xcode-dd-sweep && cd xcode-dd-sweep
./install.sh
```

The installer previews what would be deleted (dry run), then schedules the job.

Options:

```bash
./install.sh --report-only   # cautious start: only logs what it WOULD delete
./install.sh --only-when-low # never clean on a schedule; only when free space < floor
                             # (keeps your DerivedData/indexes warm until space is short)
./install.sh --repos ~/src   # your checkouts live elsewhere (repeatable)
./install.sh --no-repos      # don't look inside checkouts
./install.sh --sim-idle 24   # low space: erase simulators unused 24h (default 12h)
./install.sh --keep-sim 'Signoff*'   # never erase these simulators (repeatable)
./install.sh --no-sim-erase  # never erase simulators
./install.sh --floor 25      # 256 GB Mac? lower the low-space floor
./install.sh --hours 24      # keep idle builds longer
./install.sh --no-notify     # no alerts
./install.sh --uninstall
```

Re-run `./install.sh` after `git pull` to upgrade.

## Check what it's doing

```bash
tail -30 ~/Library/Logs/xcode-dd-sweep.log         # DEL / SKIP lines per run
xcode-dd-sweep                                     # dry run right now (if ~/.local/bin is on PATH)
launchctl print gui/$(id -u)/com.meesho.xcode-dd-sweep | grep -E 'runs|last exit'
launchctl print gui/$(id -u)/com.meesho.xcode-dd-sweep.low | grep -E 'runs|last exit'
grep 'free change' ~/Library/Logs/xcode-dd-sweep.log | tail   # real space gained per run
```

If runs keep logging `PRESSURE` with `skipped N as live` and little reclaimed,
something is holding large build dirs open — usually a long-running Xcode or
indexer. Quit Xcode (or reboot) and the next run will clear them.

**No alert showing up?** System Settings → Notifications → *Script Editor* → allow.
