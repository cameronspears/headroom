#!/bin/bash
# Usage: bench/compare.sh <label> <naive|headroom> < commands.txt
# Runs a batch of commands either all at once (naive) or through `headroom run`, and reports wall time
# and megabytes written to swap. Safety: stops everything if 2 GB gets written to swap.
LABEL=$1; MODE=$2; DIR=$(cd "$(dirname "$0")" && pwd); CMDS=$(cat)
swap() { vm_stat | awk '/Swapouts/{gsub(/\./,"",$2); print int($2*16/1024)}'; }
base=$(swap); start=$(python3 -c 'import time;print(time.time())')
if [ "$MODE" = naive ]; then
  ( while IFS= read -r c; do sh -c "$c" & done <<< "$CMDS"; wait ) & RUN=$!
else
  printf '%s\n' "$CMDS" | "$DIR/../.build/release/headroom" run --label "$LABEL" > "$DIR/$LABEL.log" 2>&1 & RUN=$!
fi
cut=""
while kill -0 $RUN 2>/dev/null; do
  if (( $(swap) - base > 2048 )); then pkill -P $RUN; kill $RUN; pkill -f "headroom-render|hogjob"; cut=" (STOPPED BY SAFETY CUTOFF)"; break; fi
  sleep 0.5
done
wait $RUN 2>/dev/null
end=$(python3 -c "import time;print(round(time.time()-$start,1))")
echo "$LABEL: ${end}s, written to swap $(( $(swap) - base )) MB$cut"
