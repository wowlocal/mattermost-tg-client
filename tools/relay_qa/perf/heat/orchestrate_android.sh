#!/bin/bash
# Heat check on Android (selftest 2026-12-21): 60 s idle, 300 s agent task, 120 s after; per-window CPU of Relay,
# surfaceflinger and system_server (ticks of 10 ms) and the frames Relay rendered (dumpsys gfxinfo, reset per window).
# usage: orchestrate_android.sh <label> <lane> <serial>   (copy android_sampler.sh to Mojo first)
set -u
L=$1; LANE=$2; SER=$3; PKG=org.relaychat.android.debug
H=$(cd "$(dirname "$0")" && pwd); OUT=${HEAT_OUT:-$HOME/relay-builds/qa/evidence/heat}; D=$OUT/$L; mkdir -p $D
QA=$(cd "$H/../.." && pwd); RD=/Users/mojo/relay-builds/relay-qa/selftest
A="\$HOME/Library/Android/sdk/platform-tools/adb -s $SER"
R() { rex -S Mojo run -s mojo-build-jobs --focus=false --wait --shell=none -- /bin/bash -lc "$1" >/dev/null 2>&1; }
gfx() { R "$A shell dumpsys gfxinfo $PKG > $RD/$L-gfx-$1.txt; $A shell dumpsys gfxinfo $PKG reset >/dev/null"; }
cd $QA
python3 qa.py launch -d $LANE >/dev/null 2>&1; sleep 20
rex -S Mojo run -s mojo-build-jobs --focus=false --label selftest-asampler-$L --shell=none -- /bin/bash $RD/android_sampler.sh $SER $PKG $RD/$L-ps.txt 520 >/dev/null 2>&1
gfx start; echo "idle $(date +%s)" > $D/phases.txt; sleep 60
gfx idle; echo "task $(date +%s)" >> $D/phases.txt
python3 $H/drive_task.py $LANE 300 $D/commands.jsonl > $D/drive.out 2>&1
gfx task; echo "after $(date +%s)" >> $D/phases.txt
python3 qa.py shot $D/after-task.png -d $LANE >/dev/null 2>&1
sleep 120
gfx after; echo "end $(date +%s)" >> $D/phases.txt
until rex -S Mojo cp -s mojo-build-jobs :$RD/$L-ps.txt $D/ps.txt >/dev/null 2>&1 && grep -q "^@end" $D/ps.txt; do sleep 10; done
for w in idle task after; do rex -S Mojo cp -s mojo-build-jobs :$RD/$L-gfx-$w.txt $D/gfx-$w.txt >/dev/null 2>&1; done
echo DONE >> $D/phases.txt
