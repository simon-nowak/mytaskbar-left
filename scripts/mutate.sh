#!/usr/bin/env bash
# mutate.sh — run every mutation probe script in tests-mutation/ and tally the verdicts.
#
# Each probe script injects one defect, runs its matching test, and restores the file
# (even on failure, via its own try/finally). A PATTERN-MISSING means the probe's target
# line no longer exists in the source — an inert probe that silently reports nothing, which
# reads as a pass unless it is called out explicitly. Both PATTERN-MISSING and NOT CAUGHT
# are treated as failures here.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MUT_DIR="$ROOT/tests-mutation"

SCRIPTS=(mutate.py mutate93.py mutate94.py mutate96.py mutate97.py mutate99.py
          mutate100.py mutate101.py mutate102.py mutate103.py mutate11g.py mutate104.py)

total_caught=0 total_not_caught=0 total_pattern_missing=0 total_build_error=0
status=0

for s in "${SCRIPTS[@]}"; do
  path="$MUT_DIR/$s"
  if [[ ! -f "$path" ]]; then
    echo "!!! MISSING SCRIPT: $s" >&2
    status=1
    continue
  fi
  echo "=== $s ==="
  out="$(python3 "$path" 2>&1)"
  echo "$out"

  caught=$(grep -cE '^[[:space:]]*caught([[:space:]]|\()' <<<"$out")
  not_caught=$(grep -c '!!! NOT CAUGHT' <<<"$out")
  pattern_missing=$(grep -c 'PATTERN-MISSING' <<<"$out")
  build_error=$(grep -c 'BUILD-ERROR' <<<"$out")
  script_total=$((caught + not_caught + pattern_missing + build_error))

  echo "--- $s: $caught caught, $not_caught NOT CAUGHT, $pattern_missing PATTERN-MISSING, $build_error BUILD-ERROR (of $script_total probes) ---"
  echo

  total_caught=$((total_caught + caught))
  total_not_caught=$((total_not_caught + not_caught))
  total_pattern_missing=$((total_pattern_missing + pattern_missing))
  total_build_error=$((total_build_error + build_error))
done

grand_total=$((total_caught + total_not_caught + total_pattern_missing + total_build_error))
echo "================================================================"
echo "GRAND TOTAL: $grand_total probes -> $total_caught caught, $total_not_caught NOT CAUGHT, $total_pattern_missing PATTERN-MISSING, $total_build_error BUILD-ERROR"

if [[ "$total_not_caught" -gt 0 || "$total_pattern_missing" -gt 0 || "$total_build_error" -gt 0 ]]; then
  echo "!!! FAILURE: probes were not caught, went pattern-missing (inert probe), or failed to build." >&2
  status=1
else
  echo "ALL PROBES CAUGHT."
fi

# Probes only ever patch files under Sources/ and Tests/, so the check is scoped to those:
# a whole-repo check also fails on the contributor's unrelated work in progress, which
# is a false failure that says "mutation testing is broken" when nothing is. A probe patches
# the working tree and restores it, so the only evidence of a failure to restore is the working
# tree differing from the index — compare against the index (git diff), not git status, which
# would also flag staged-but-already-restored files as if they were leftover patches. A real
# leftover patch is still a hard failure.
if ! dirty="$(cd "$ROOT" && git diff --name-only -- Sources Tests 2>/dev/null)"; then
  echo "NOTE: not a git checkout (or git unavailable) — skipping the restore-check." >&2
elif [[ -n "$dirty" ]]; then
  echo "!!! FAILURE: Sources/Tests not clean after mutation run — a probe did not restore its file:" >&2
  echo "$dirty" >&2
  status=1
fi

exit $status
