#!/usr/bin/env bash
# Exp 6: priority + preemption (Volcano `preempt` action, same queue team-a).
# Low job fills 12/12 GPUs, then a high-priority job (2 x 2 GPU) arrives.
#   6a: low job is elastic (6 workers, minAvailable=3)
#   6b: low job is a strict gang (6 workers, minAvailable=6)
#   6c: 6b with queue capability raised, to isolate gang's preemption protection
set -uo pipefail
cd "$(dirname "$0")/../.."
GEN="python3 workloads/generator.py"
nrun()   { kubectl get pods -l job=$1 --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' '; }
summary(){ for j in "$@"; do printf "  %-8s running=%s pending=%s\n" $j "$(nrun $j)" \
             "$(kubectl get pods -l job=$j --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')"; done; }
clean()  { kubectl delete vcjob -l app=train --wait=true >/dev/null 2>&1; until [ -z "$(kubectl get pods -l app=train --no-headers 2>/dev/null)" ]; do sleep 1; done; }
evictions(){ kubectl get events --sort-by=.lastTimestamp -o custom-columns='TIME:.lastTimestamp,REASON:.reason,FROM:.source.component,OBJ:.involvedObject.name,MSG:.message' --no-headers \
             | grep -E "$1" | grep -vE 'Scheduled|Pulled|Created|Started|Killing' | tail -8 | cut -c1-170 | sed 's/^/  /'; }

run_case() { # $1=label $2=low minAvailable
  clean
  echo "### $1: low = 6 x 2 GPU train-low (minAvailable=$2), fills 12/12"
  $GEN --name ${1}-low --team team-a --workers 6 --gpu 2 --min-available $2 --priority train-low --duration 900 | kubectl apply -f - >/dev/null
  until [ "$(nrun ${1}-low)" -ge 6 ]; do sleep 1; done; summary ${1}-low
  echo "  submit high = 2 x 2 GPU train-high (minAvailable=2)"
  local t0=$(date +%s)
  $GEN --name ${1}-high --team team-a --workers 2 --gpu 2 --priority train-high --duration 900 | kubectl apply -f - >/dev/null
  local ok=0
  for i in $(seq 1 60); do [ "$(nrun ${1}-high)" -ge 2 ] && { ok=1; break; }; sleep 1; done
  if [ $ok = 1 ]; then echo "  high job fully Running after $(( $(date +%s)-t0 ))s"; else echo "  high job NOT running after 60s"; fi
  sleep 3; summary ${1}-low ${1}-high
  echo "  podgroups:"; kubectl get podgroup -o custom-columns='PG:.metadata.name,PHASE:.status.phase,MIN:.spec.minMember,RUNNING:.status.running' --no-headers | grep "^$1" | sed 's/^/    /'
  echo "  low vcjob: $(kubectl get vcjob ${1}-low -o jsonpath='state={.status.state.phase} running={.status.running} pending={.status.pending} retry={.status.retryCount}')"
  echo "  preemption-related events:"; evictions "$1-"
  [ $ok = 0 ] && { echo "  high podgroup conditions:"; kubectl get podgroup -o name | grep "$1-high" | xargs -I{} kubectl get {} -o jsonpath='{range .status.conditions[*]}    [{.type}] {.reason}: {.message}{"\n"}{end}' | cut -c1-220; }
}
run_case e6a 3
echo
run_case e6b 6
echo
echo "### e6c: same as e6b, but team-a capability raised to 24 GPU so the queue quota check passes"
kubectl patch queue team-a --type=merge -p '{"spec":{"capability":{"nvidia.com/gpu":24}}}' >/dev/null
sleep 3
run_case e6c 6
kubectl apply -f volcano/queues.yaml >/dev/null && echo "  (team-a capability restored to 12)"
clean; echo; echo "### cleanup done"
