#!/bin/bash
# Starts 6 copies of a heavy test job at once, the way an agent might start renders. Used for screenshots.
JOB="$1"; GB="${2:-1.2}"
sleep 1.5
for i in 1 2 3 4 5 6; do "$JOB" "$GB" > /dev/null & done
wait
