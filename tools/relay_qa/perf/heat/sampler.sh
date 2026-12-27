#!/bin/bash
# Mojo side: every 5 s, all processes' cumulative CPU time (ps), for DURATION s. Usage: sampler.sh <out> <duration>
out=$1; dur=$2; end=$(( $(date +%s) + dur ))
: > "$out"
while [ "$(date +%s)" -lt "$end" ]; do
  echo "@ $(python3 -c 'import time;print(round(time.time(),2))')" >> "$out"
  ps -A -o pid=,ppid=,time=,command= | cut -c1-220 >> "$out"
  sleep 5
done
echo "@end" >> "$out"
