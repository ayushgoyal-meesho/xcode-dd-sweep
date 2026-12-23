# shellcheck shell=bash
# wt integration: keep seeded packages, guard the package cache, clean up after worktrees
# removed without `wt rm`.
. "$ROOT/test/fixture.sh"

# --- keep SourcePackages of worktrees that still exist ------------------------------------

test_wt_owned_dd_keeps_sourcepackages() {
  setup; local w d; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w")
  sweep_run --apply
  exists "$d/SourcePackages/checkouts/pkg/a.swift" "packages deleted"
  exists "$d/.wt-owner"; exists "$d/info.plist"
  gone "$d/Build"; gone "$d/Index.noindex"; gone "$d/Logs"
  assert_contains "$SWEEP_OUT" "TRIM  Meesho-aaa"
}

test_trimmed_dd_not_candidate_again() {
  setup; local w d; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w")
  sweep_run --apply; sweep_run --apply
  assert_not_contains "$SWEEP_OUT" "Meesho-aaa" "logged again after trimming"
  exists "$d/SourcePackages"
}

test_pressure_mode_keeps_sourcepackages() {
  setup; local w d; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w")
  # idle threshold far away, so only pressure mode can pick it
  SWEEP_OUT=$(HOME="$HOME" XDS_TMP_ROOT="$T/tmp" XDS_XCRUN="$FAKE/xcrun" XDS_FREE_KB=$((10*1048576)) \
    bash "$ROOT/bin/xcode-dd-sweep.sh" --apply --hours 1000 --grace 5 --floor 40 2>&1)
  assert_contains "$SWEEP_OUT" "PRESSURE"
  exists "$d/SourcePackages/checkouts/pkg/a.swift" "pressure deleted packages"
  gone "$d/Build"
}

test_unowned_dd_deleted_whole() {
  setup; local d; d=$(mkdd Meesho-bbb)
  sweep_run --apply
  gone "$d"
  assert_contains "$SWEEP_OUT" "DEL   Meesho-bbb"
}

test_dry_run_changes_nothing() {
  setup; local w d; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w")
  local g; g=$(mkgolden old1)
  local w2 d2 r2; w2="$T/wts/gone"; d2=$(mkdd Meesho-ggg "$w2"); r2=$(register_wt "$w2" "$d2")
  add_sim U1 "WT gone" Shutdown "$w2"
  sweep_run
  exists "$d/Build"; exists "$g"; exists "$d2"; exists "$r2"; exists "$WTC/sims/U1.json"
  assert_eq "$(cut -d'|' -f1 "$FAKE_SIMS")" "U1"
  assert_contains "$SWEEP_OUT" "WOULD TRIM  Meesho-aaa"
}

test_no_wt_flag_restores_old_behaviour() {
  setup; local w d; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w")
  sweep_run --apply --no-wt
  gone "$d"
}

# --- package cache (WorktreeCache/spm) -----------------------------------------------------

test_live_golden_protected() {
  setup; local g w d; g=$(mkgolden live1); w=$(mkwt a)
  d=$(mkdd Meesho-aaa "$w" "$g")
  sweep_run --apply
  exists "$g/golden.json" "golden used by a live worktree deleted"
}

test_unused_golden_idle_deleted() {
  setup; local g; g=$(mkgolden old1)
  sweep_run --apply
  gone "$g"
  assert_contains "$SWEEP_OUT" "DEL   spm/17A400/old1"
}

test_unused_recent_golden_kept() {
  setup; local g; g=$(mkgolden new1); touch "$g/.last-used"
  sweep_run --apply
  exists "$g"
}

test_golden_being_built_kept() {
  setup; local g; g=$(mkgolden old1); mkdir "$g.lock"
  sweep_run --apply
  exists "$g"
}

test_golden_days_option() {
  setup; local g; g=$(mkgolden old1)
  sweep_run --apply --golden-days 60
  exists "$g"
}

# --- orphan pass: worktree folder gone (Claude ExitWorktree, git worktree remove) -----------

test_orphan_entry_cleans_owned_dd_and_wt_sim() {
  setup; local w d r
  w="$T/wts/gone"; d=$(mkdd Meesho-ggg "$w"); r=$(register_wt "$w" "$d")
  add_sim U1 "WT gone" Shutdown "$w"
  sweep_run --apply
  gone "$d" "orphan DerivedData kept"
  gone "$r" "registry entry kept"
  gone "$WTC/sims/U1.json"
  assert_eq "$(cat "$FAKE_SIMS")" "" "simulator not deleted"
  assert_contains "$SWEEP_OUT" "worktree gone"
}

test_orphan_dd_found_without_registry_dd_field() {
  setup; local w d r; w="$T/wts/gone"; d=$(mkdd Meesho-ggg "$w"); r=$(register_wt "$w" "")
  sweep_run --apply
  gone "$d"; gone "$r"
}

test_orphan_pass_keeps_live_dd_and_booted_sim() {
  setup; local w d r
  w="$T/wts/gone"; d=$(mkdd Meesho-ggg "$w"); r=$(register_wt "$w" "$d")
  touch "$d/Logs/Build/now"                       # Xcode still writing
  add_sim U1 "WT gone" Booted "$w"
  sweep_run --apply
  exists "$d/Build" "live DerivedData deleted"
  exists "$WTC/sims/U1.json"; assert_eq "$(cut -d'|' -f1 "$FAKE_SIMS")" "U1" "booted sim deleted"
  exists "$r" "entry dropped while things remain (next run must retry)"
}

test_orphan_deleted_parent_still_gone() {
  setup; local w d r; w="$T/wts/deleted-parent/wt"; d=$(mkdd Meesho-ppp "$w"); r=$(register_wt "$w" "$d")
  sweep_run --apply
  gone "$d"; gone "$r"
}

test_orphan_unmounted_volume_is_away() {
  # worktree on a volume that isn't mounted: not gone, just away
  setup; local w d r; w="/Volumes/xds-not-mounted-$$/wt"; d=$(mkdd Meesho-vvv "$w"); r=$(register_wt "$w" "$d")
  sweep_run --apply
  exists "$r"; exists "$d/SourcePackages"
}

test_unregistered_sims_and_dd_untouched() {
  setup; local w; w="$T/wts/gone"
  add_sim U2 "WT stray" Shutdown                  # WT-named but not registered
  add_sim U3 "iPhone 16e" Shutdown "$w"           # registered to a gone worktree, but not WT-named
  sweep_run --apply
  assert_contains "$(cut -d'|' -f1 "$FAKE_SIMS" | tr '\n' ' ')" "U2"
  assert_contains "$(cut -d'|' -f1 "$FAKE_SIMS" | tr '\n' ' ')" "U3"
}

test_simctl_failure_keeps_entries() {
  setup; local w r; w="$T/wts/gone"; r=$(register_wt "$w" "")
  add_sim U1 "WT gone" Shutdown "$w"
  FAKE_SIMCTL_FAIL=1 sweep_run --apply
  exists "$WTC/sims/U1.json" "sim entry dropped because simctl failed"
  exists "$r"
}

test_vanished_sim_entry_dropped() {
  setup; local w r; w="$T/wts/gone"; r=$(register_wt "$w" "")
  printf '{"worktree": "%s", "name": "WT gone"}\n' "$w" > "$WTC/sims/U9.json"   # deleted by hand
  sweep_run --apply
  gone "$WTC/sims/U9.json"; gone "$r"
}

test_live_worktree_entry_untouched() {
  setup; local w d r; w=$(mkwt a); d=$(mkdd Meesho-aaa "$w"); r=$(register_wt "$w" "$d")
  add_sim U1 "WT a" Shutdown "$w"
  sweep_run --apply
  exists "$r"; exists "$WTC/sims/U1.json"; assert_eq "$(cut -d'|' -f1 "$FAKE_SIMS")" "U1"
}
