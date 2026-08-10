#!/usr/bin/env bash
# check-invariants.sh — executable form of the structural rules previously checked by hand.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$ROOT/Sources"
MODEL="$SRC/MyTaskbar/WindowModel.swift"

status=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; status=1; }

# Strip Swift line comments so a check matches code, not an explanatory comment about the
# forbidden pattern (e.g. WindowSource.swift and BarView.swift both mention these by name to
# explain why they are NOT used).
code_grep() { # code_grep <pattern> <path...>
  local pattern="$1"; shift
  sed 's|//.*||' "$@" | grep -nE "$pattern"
}

# I2 (no self-generated wakeups): no Timer / DispatchSourceTimer / CADisplayLink /
# scheduledTimer / repeats: anywhere in Sources/. One-shot asyncAfter is permitted.
if hits="$(code_grep 'Timer|DispatchSourceTimer|CADisplayLink|scheduledTimer|repeats:' "$SRC"/MyTaskbar/*.swift)"; then
  fail "I2 (no self-generated wakeups) — found:"
  echo "$hits" >&2
else
  pass "I2 (no self-generated wakeups)"
fi

# I3 (titles from Accessibility only): no kCGWindowName in Sources/.
if hits="$(code_grep 'kCGWindowName' "$SRC"/MyTaskbar/*.swift)"; then
  fail "I3 (titles from Accessibility only) — found:"
  echo "$hits" >&2
else
  pass "I3 (titles from Accessibility only)"
fi

# I6 (the reducer stays pure): WindowModel.swift imports only Foundation, and no
# Accessibility type appears in it.
imports="$(sed 's|//.*||' "$MODEL" | grep -E '^\s*import\s' | grep -v 'import Foundation')"
ax_hits="$(code_grep 'AXUIElement|AXObserver|ElementRef' "$MODEL")"
if [[ -n "$imports" || -n "$ax_hits" ]]; then
  fail "I6 (the reducer stays pure) — found:"
  [[ -n "$imports" ]] && echo "$imports" >&2
  [[ -n "$ax_hits" ]] && echo "$ax_hits" >&2
else
  pass "I6 (the reducer stays pure)"
fi

# No @unchecked Sendable and no withAlphaComponent in Sources/ (code, not comments).
if hits="$(code_grep '@unchecked Sendable' "$SRC"/MyTaskbar/*.swift)"; then
  fail "no @unchecked Sendable — found:"
  echo "$hits" >&2
else
  pass "no @unchecked Sendable"
fi

if hits="$(code_grep 'withAlphaComponent' "$SRC"/MyTaskbar/*.swift)"; then
  fail "no withAlphaComponent — found:"
  echo "$hits" >&2
else
  pass "no withAlphaComponent"
fi

exit $status
