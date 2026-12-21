#!/bin/bash
# usage: attribute.sh <label> <lane> (copy sampler.sh to Mojo first, as orchestrate.sh says)
# rc-3 attribution: 60 s windows. W1 nothing; W2 the strip alone (island-demo working, no page); W3 nothing again;
# W4 a real agent page held + its strip (one open, then idle); W5 after stop-all (task stopped).
set -u
L=$1; LANE=$2
H=$(cd "$(dirname "$0")" && pwd); OUT=${HEAT_OUT:-$HOME/relay-builds/qa/evidence/heat}; D=$OUT/$L; mkdir -p $D
QA=$(cd "$H/../.." && pwd)
RD=/Users/mojo/relay-builds/relay-qa/selftest
cd $QA
S() { python3 qa.py setup "agent-browser $*" -d $LANE > /dev/null 2>&1; }
S do=stop-all; S do=island-demo state=off
python3 qa.py launch -d $LANE >/dev/null 2>&1; sleep 20
S do=stop-all; S do=island-demo state=off
rex -S Mojo run -s mojo-build-jobs --focus=false --label selftest-sampler-$L --shell=none -- /bin/bash $RD/sampler.sh $RD/$L-ps.txt 330 >/dev/null 2>&1
echo "w1_nothing $(date +%s)" > $D/phases.txt; sleep 60
S do=island-demo state=working
echo "w2_strip_only $(date +%s)" >> $D/phases.txt; sleep 3; python3 qa.py shot $D/w2.png -d $LANE >/dev/null 2>&1; sleep 57
S do=island-demo state=off
echo "w3_nothing $(date +%s)" >> $D/phases.txt; sleep 60
LANE=$LANE python3 - <<'PY'
import json,os,sys
sys.path.insert(0, os.getcwd())
import seed
cfg=json.load(open("devices.json"))
s=seed.Seeder(os.environ["LANE"],cfg["devices"][os.environ["LANE"]])
c=s.op("agent_command",action="open",url="http://127.0.0.1:8895/dns.html",task="selftest-attrib",title="Attrib",timeout_ms=60000)
print(s.op("agent_result",id=c["id"],wait=60).get("state"))
PY
echo "w4_page_and_strip $(date +%s)" >> $D/phases.txt; sleep 3; python3 qa.py shot $D/w4.png -d $LANE >/dev/null 2>&1; sleep 57
S do=stop-all
echo "w5_stopped $(date +%s)" >> $D/phases.txt; sleep 3; python3 qa.py shot $D/w5.png -d $LANE >/dev/null 2>&1; sleep 57
echo "end $(date +%s)" >> $D/phases.txt
until rex -S Mojo cp -s mojo-build-jobs :$RD/$L-ps.txt $D/ps.txt >/dev/null 2>&1 && grep -q "^@end" $D/ps.txt; do sleep 10; done
echo DONE >> $D/phases.txt
