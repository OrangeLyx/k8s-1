#!/usr/bin/env bash
# Exp 3: gang scheduling. Training job = 4 workers x 2 GPU. A blocker (3 x 2 GPU) leaves room for exactly 3 workers.
set -uo pipefail
cd "$(dirname "$0")/../.."
GEN="python3 workloads/generator.py"
count()  { until [ "$(kubectl get pods -l job=$1 --no-headers 2>/dev/null | wc -l)" -ge "$2" ]; do sleep 1; done; }
nrun()   { kubectl get pods -l job=$1 --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' '; }
summary(){ for j in "$@"; do printf "  %-10s pods=%s running=%s pending=%s\n" $j \
             "$(kubectl get pods -l job=$j --no-headers 2>/dev/null | wc -l | tr -d ' ')" "$(nrun $j)" \
             "$(kubectl get pods -l job=$j --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')"; done; }
gpu_used(){ kubectl get pods -l app=train --field-selector=status.phase=Running -o json | python3 -c '
import json,sys,collections; c=collections.Counter()
for p in json.load(sys.stdin)["items"]:
    c[p["metadata"]["labels"]["job"]]+=sum(int(x["resources"]["requests"].get("nvidia.com/gpu",0)) for x in p["spec"]["containers"])
print("  GPUs held by running pods:", dict(c), "total", sum(c.values()), "/ 12")'; }
blocker(){ $GEN --name e3-other --team team-b --scheduler default --workers 3 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
           count e3-other 3; kubectl wait --for=condition=Ready pod -l job=e3-other --timeout=60s >/dev/null; }
wait_all(){ local t0=$(date +%s); until [ "$(nrun $1)" -ge 4 ]; do sleep 1; done; echo "  all 4 workers of $1 Running after $(( $(date +%s)-t0 ))s"; }
clean()  { kubectl delete job,vcjob -l app=train --wait=true >/dev/null 2>&1; until [ -z "$(kubectl get pods -l app=train --no-headers 2>/dev/null)" ]; do sleep 1; done; }

clean
echo "### A. default scheduler: blocker 6 GPU, then train 4 x 2 GPU"
blocker
$GEN --name e3-def --scheduler default --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
count e3-def 4; sleep 8; summary e3-other e3-def; gpu_used
P=$(kubectl get pods -l job=e3-def --field-selector=status.phase=Pending -o jsonpath='{.items[0].metadata.name}')
echo -n "  pending worker reason: "; kubectl get events --field-selector involvedObject.name=$P,reason=FailedScheduling -o jsonpath='{.items[-1:].message}' | cut -c1-80; echo
echo "  -> 6 GPUs allocated to a job that cannot start training (needs all 4 ranks). Releasing blocker..."
kubectl delete job e3-other --wait=false >/dev/null; wait_all e3-def
clean

echo; echo "### B. volcano gang (minAvailable=4): blocker 6 GPU, then train 4 x 2 GPU"
blocker
$GEN --name e3-vc --scheduler volcano --team team-a --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
sleep 10; summary e3-other e3-vc; gpu_used
PG=$(kubectl get podgroup -o name | grep e3-vc)
echo "  podgroup: $(kubectl get $PG -o jsonpath='phase={.status.phase} minMember={.spec.minMember} running={.status.running}')"
echo "  podgroup conditions: $(kubectl get $PG -o jsonpath='{range .status.conditions[*]}[{.type}] {.reason}: {.message} {end}' | cut -c1-200)"
echo "  -> 0 GPUs wasted: nothing bound until all 4 fit. Releasing blocker..."
kubectl delete job e3-other --wait=false >/dev/null; wait_all e3-vc
kubectl get pods -l job=e3-vc -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,START:.status.startTime' --no-headers | sort
clean

echo; echo "### C. deadlock: two 4 x 2 GPU jobs (16 GPU demand, 12 GPU supply)"
echo "  -- default scheduler"
$GEN --name e3-dx --scheduler default --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
$GEN --name e3-dy --scheduler default --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
count e3-dx 4; count e3-dy 4; sleep 10; summary e3-dx e3-dy; gpu_used
clean
echo "  -- volcano"
$GEN --name e3-vx --scheduler volcano --team team-a --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
$GEN --name e3-vy --scheduler volcano --team team-a --workers 4 --gpu 2 --duration 900 | kubectl apply -f - >/dev/null
sleep 15; summary e3-vx e3-vy; gpu_used
kubectl get podgroup -o custom-columns='PODGROUP:.metadata.name,PHASE:.status.phase,MIN:.spec.minMember,RUNNING:.status.running' --no-headers | grep e3-v | sed 's/^/  /'
clean; echo; echo "### cleanup done"
