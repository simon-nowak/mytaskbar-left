#!/usr/bin/env bash
# cpu-check.sh — %CPU sampler for one process, via `top`.
#
# The three-arm compare/guided harness (and its IQR/verdict machinery) was
# deleted once the CPU question it existed to answer was settled: the
# original app costs ~0.9% of one core, and any WindowServer effect is below
# the noise floor (see PLAN.md §0). Nothing here launches or quits an app
# anymore, so the "never quit what you can't relaunch" machinery is moot by
# construction. What's left is `sample`, used to watch MyTaskbar's own idle
# cost while the model layer is written.
set -euo pipefail
MEAS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/measurements"
usage() { echo "usage: cpu-check.sh sample [process-name=MyTaskbar] [samples=12]" >&2; exit 1; }

cmd_sample() {
  local name="${1:-MyTaskbar}" n="${2:-12}" vals med mm
  # top -l N+1: top's FIRST sample reports CPU-since-boot, not current load —
  # always discarded here.
  vals="$(top -l "$((n + 1))" -n 100000 -s 1 -stats pid,command,cpu -o cpu | awk -v name="$name" '
    /^Processes:/ { blk++; indata=0; next }
    /^ *PID/      { indata=1; next }
    blk >= 2 && indata && NF >= 3 {
      line=$0; cpu=$NF
      sub(/^ *[0-9]+  */, "", line); sub(/  *[0-9.]+ *$/, "", line)
      if (line == name) print cpu
    }')"
  [ -n "$vals" ] || { echo "$name: not running"; return 1; }
  med="$(printf '%s\n' "$vals" | sort -n | awk '{a[NR]=$1} END{if(NR%2)print a[(NR+1)/2]; else printf "%.2f\n",(a[NR/2]+a[NR/2+1])/2}')"
  mm="$(printf '%s\n' "$vals" | sort -n | awk 'NR==1{lo=$1;hi=$1} {if($1<lo)lo=$1; if($1>hi)hi=$1} END{print lo, hi}')"
  mkdir -p "$MEAS_DIR"
  local out="$MEAS_DIR/$(date +%Y%m%d-%H%M%S)-${name}.txt"
  printf '%s: samples=%d median=%s%% min=%s%% max=%s%%\n' "$name" "$n" "$med" "${mm% *}" "${mm#* }" | tee "$out"
}
[ "${1:-}" = sample ] || usage
shift; cmd_sample "$@"
