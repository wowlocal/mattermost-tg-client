#!/bin/bash
# Mojo side, Android: every 5 s, the CPU ticks (utime+stime, /proc/<pid>/stat) of Relay, surfaceflinger and
# system_server on one emulator, for DURATION s; gfxinfo is reset now and dumped at the end of each window the
# orchestrator marks. usage: android_sampler.sh <serial> <package> <out> <duration>
S=$1; P=$2; out=$3; dur=$4; A="$HOME/Library/Android/sdk/platform-tools/adb -s $S"
end=$(( $(date +%s) + dur )); : > "$out"
while [ "$(date +%s)" -lt "$end" ]; do
  line="@ $(python3 -c 'import time;print(round(time.time(),2))')"
  for name in $P surfaceflinger system_server; do
    pid=$($A shell pidof $name 2>/dev/null | awk '{print $1}')
    t=$($A shell cat /proc/$pid/stat 2>/dev/null | awk '{print $14+$15}')
    line="$line $name=${t:-0}"
  done
  echo "$line" >> "$out"; sleep 5
done
echo "@end" >> "$out"
