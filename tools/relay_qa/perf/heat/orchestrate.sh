#!/bin/bash
# Heat check (selftest 2026-12-21): Relay's CPU on a Mojo simulator while the dev bot drives the agent browser.
# usage: orchestrate.sh <label> <lane> <udid>   (60 s idle, 300 s agent task, 175 s after; results in $HEAT_OUT/<label>)
# Once: rex -S Mojo cp -s mojo-build-jobs sampler.sh :/Users/mojo/relay-builds/relay-qa/selftest/sampler.sh
# Then: python3 analyze.py <dir> <udid>; python3 hotframes.py <dir>/relay.sample.txt (and backboardd.sample.txt).
set -u
L=$1; LANE=$2; UDID=$3
H=$(cd "$(dirname "$0")" && pwd); OUT=${HEAT_OUT:-$HOME/relay-builds/qa/evidence/heat}; D=$OUT/$L; mkdir -p $D
QA=$(cd "$H/../.." && pwd)
R="rex -S Mojo run -s mojo-build-jobs --focus=false --wait --shell=none --"
RD=/Users/mojo/relay-builds/relay-qa/selftest
cd $QA
python3 qa.py launch -d $LANE >/dev/null 2>&1; sleep 20
rex -S Mojo run -s mojo-build-jobs --focus=false --label selftest-sampler-$L --shell=none -- /bin/bash $RD/sampler.sh $RD/$L-ps.txt 560 >/dev/null 2>&1
echo "base_start $(date +%s)" > $D/phases.txt; sleep 60
echo "task_start $(date +%s)" >> $D/phases.txt
( sleep 200; $R /bin/bash -lc "P=\$(ps -A -o pid=,command= | grep $UDID | grep 'Telegram.app/Telegram' | grep -v grep | awk '{print \$1}' | head -1); B=\$(ps -A -o pid=,ppid=,command= | awk -v l=\$(pgrep -f 'Devices/$UDID/data/var/run/launchd_bootstrap') '\$2==l && /backboardd/ {print \$1}'); sample \$P 10 -file $RD/$L-relay.sample.txt >/dev/null 2>&1 & sample \$B 10 -file $RD/$L-backboardd.sample.txt >/dev/null 2>&1; wait" >/dev/null 2>&1 ) &
python3 $H/drive_task.py $LANE 300 $D/commands.jsonl > $D/drive.out 2>&1
echo "task_end $(date +%s)" >> $D/phases.txt
python3 qa.py shot $D/after-task.png -d $LANE >/dev/null 2>&1
sleep 175
echo "after_end $(date +%s)" >> $D/phases.txt
until rex -S Mojo cp -s mojo-build-jobs :$RD/$L-ps.txt $D/ps.txt >/dev/null 2>&1 && grep -q "^@end" $D/ps.txt; do sleep 10; done
for f in relay.sample.txt backboardd.sample.txt; do rex -S Mojo cp -s mojo-build-jobs :$RD/$L-$f $D/$f >/dev/null 2>&1; done
python3 qa.py setup "agent-browser do=state" -d $LANE > $D/agent-state-end.json 2>&1
echo DONE >> $D/phases.txt
