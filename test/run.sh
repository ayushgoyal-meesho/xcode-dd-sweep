#!/bin/bash
# Test runner: test/run.sh [file...]. Each test_* function runs in its own subshell
# with a fresh temp HOME. ONLY=<regex> picks tests by name.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd); export ROOT
# Safety: tests run the sweep with --apply. Without these overrides it would sweep the
# real /private/tmp and simulators, so refuse to run against a script that lacks them.
for v in XDS_TMP_ROOT XDS_XCRUN XDS_FREE_KB; do
  grep -q "$v" "$ROOT/bin/xcode-dd-sweep.sh" || { echo "bin/xcode-dd-sweep.sh lacks $v: refusing to run tests" >&2; exit 2; }
done
files=("$@"); [ ${#files[@]} -gt 0 ] || files=("$ROOT"/test/*_test.sh)
pass=0; failed=()
for f in "${files[@]}"; do
  # shellcheck source=/dev/null
  . "$f"
  for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
    [ -n "${ONLY:-}" ] && ! [[ $t =~ $ONLY ]] && continue
    T=$(mktemp -d "${TMPDIR%/}/xds-test.XXXXXX")
    if ( set -u; T=$T; cd "$T"; "$t" ) >"$T.out" 2>&1; then
      echo "  ok    $t"; pass=$((pass+1))
    else
      echo "  FAIL  $t"; sed 's/^/    /' "$T.out" | tail -20; failed+=("$t")
    fi
    rm -rf "$T" "$T.out"
  done
  for t in $(declare -F | awk '{print $3}' | grep '^test_'); do unset -f "$t"; done
done
echo "$pass passed, ${#failed[@]} failed"
[ ${#failed[@]} -eq 0 ] || { echo "failed: ${failed[*]}"; exit 1; }
