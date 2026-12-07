#!/usr/bin/env bash
# Exp 5: queue fair share + reclaim. team-a and team-b weight 1:1 on a 12-GPU cluster.
#   1) team-a alone: elastic job 6 x 2 GPU (minAvailable=2) borrows the whole cluster
#   2) team-b arrives: strict gang 3 x 2 GPU (= its deserved 6 GPU)
#   expected: `reclaim` evicts team-a's borrowed surplus until each queue holds its deserved share
set -uo pipefail
cd "$(dirname "$0")/../.."
GEN="python3 workloads/generator.py"
M="/api/v1/namespaces/volcano-system/services/volcano-scheduler-service:8080/proxy/metrics"
nrun()  { kubectl get pods -l job=$1 --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' '; }
qstat() { kubectl get --raw "$M" | python3 scripts/queue_stats.py | grep -E "team-a|team-b"; }
clean() { kubectl delete vcjob -l app=train --wait=true >/dev/null 2>&1; until [ -z "$(kubectl get pods -l app=train --no-headers 2>/dev/null)" ]; do sleep 1; done; }

clean
echo "### 1. team-a alone: elastic 6 x 2 GPU (minAvailable=2)"
$GEN --name e5-a --team team-a --workers 6 --gpu 2 --min-available 2 --priority train-low --duration 900 | kubectl apply -f - >/dev/null
until [ "$(nrun e5-a)" -ge 6 ]; do sleep 1; done; sleep 3
echo "  e5-a running=$(nrun e5-a)  (borrowing idle capacity)"; qstat

echo; echo "### 2. team-b arrives: strict gang 3 x 2 GPU (minAvailable=3)"
t0=$(date +%s)
$GEN --name e5-b --team team-b --workers 3 --gpu 2 --priority train-low --duration 900 | kubectl apply -f - >/dev/null
ok=0; for i in $(seq 1 90); do [ "$(nrun e5-b)" -ge 3 ] && { ok=1; break; }; sleep 1; done
[ $ok = 1 ] && echo "  e5-b fully Running after $(( $(date +%s)-t0 ))s" || echo "  e5-b NOT running after 90s"
sleep 5
echo "  e5-a running=$(nrun e5-a)   e5-b running=$(nrun e5-b)"; qstat
echo "  eviction events:"
kubectl get events --sort-by=.lastTimestamp -o custom-columns='TIME:.lastTimestamp,REASON:.reason,OBJ:.involvedObject.name,MSG:.message' --no-headers \
  | grep -E 'e5-' | grep -E 'Evict|reclaim|preempt' | cut -c1-150 | sed 's/^/    /'
echo "  placement:"; kubectl get pods -l app=train --field-selector=status.phase=Running -o custom-columns='POD:.metadata.name,TEAM:.metadata.labels.team,NODE:.spec.nodeName' --no-headers | sort | sed 's/^/    /'

echo; echo "### 3. team-b finishes -> does team-a grow back?"
kubectl delete vcjob e5-b --wait=true >/dev/null
for i in $(seq 1 60); do [ "$(nrun e5-a)" -ge 6 ] && break; sleep 1; done
sleep 3; echo "  e5-a running=$(nrun e5-a)"; qstat

clean; echo; echo "### cleanup done"
