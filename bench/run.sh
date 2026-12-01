#!/bin/bash
# Usage: bench/run.sh <jobs> <GB each> <label>
# Starts N heavy jobs at once, records wall time and peak swap. Safety: kills everything if 2 GB gets written to swap or after 180 s.
N=$1; GB=$2; LABEL=$3; DIR=$(dirname "$0")
# Megabytes written to swap since boot (exact kernel counter, 16 KB pages).
swap() { vm_stat | awk '/Swapouts/{gsub(/\./,"",$2); print int($2*16/1024)}'; }
base=$(swap); peak=$base; start=$(date +%s.%N 2>/dev/null || python3 -c 'import time;print(time.time())')
start=$(python3 -c 'import time;print(time.time())')
if [ -n "$GOVERN" ]; then "$DIR/../.build/release/headroom" govern --scope $$ > "$GOVERN" 2>&1 & GOVPID=$!; sleep 0.5; fi
pids=(); for i in $(seq $N); do "$DIR/hogjob" $GB > /dev/null & pids+=($!); done
killed=""
while kill -0 "${pids[@]}" 2>/dev/null || pgrep -f "$DIR/hogjob" >/dev/null; do
  s=$(swap); (( s > peak )) && peak=$s
  el=$(python3 -c "import time;print(int(time.time()-$start))")
  if (( s - base > 2048 )) || (( el > 180 )); then
    kill -CONT "${pids[@]}" 2>/dev/null; kill -9 "${pids[@]}" 2>/dev/null; killed=" — STOPPED BY SAFETY CUTOFF"; break
  fi
  sleep 0.5
done
wait "${pids[@]}" 2>/dev/null
[ -n "$GOVPID" ] && kill -TERM $GOVPID && wait $GOVPID 2>/dev/null
end=$(python3 -c "import time;print(round(time.time()-$start,1))")
echo "$LABEL: $N jobs x ${GB} GB → ${end}s, written to swap $((peak-base)) MB$killed"
