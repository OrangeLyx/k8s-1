#!/usr/bin/env bash
# Exp 1: default kube-scheduler placement, node affinity, taints/tolerations.
set -uo pipefail
cd "$(dirname "$0")/../.."
GEN="python3 workloads/generator.py"
# apply is async: the Job controller creates pods later, so wait for them to exist first
ready() { until [ "$(kubectl get pods -l job=$1 --no-headers 2>/dev/null | wc -l)" -ge "$2" ]; do sleep 1; done
          kubectl wait --for=condition=Ready pod -l job=$1 --timeout=60s >/dev/null; }
where() { kubectl get pods -l "job=$1" -o custom-columns='POD:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName' --no-headers | sort; }

echo "### 1a. default scheduler, 3 workers x 1 GPU (no constraints)"
$GEN --name e1-spread --scheduler default --workers 3 --gpu 1 --duration 120 | kubectl apply -f - >/dev/null
ready e1-spread 3; where e1-spread

echo; echo "### 1b. required node affinity zone=c"
$GEN --name e1-affinity --scheduler default --workers 2 --gpu 1 --duration 120 \
 | python3 -c 'import json,sys; j=json.load(sys.stdin); j["spec"]["template"]["spec"]["affinity"]={"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"zone","operator":"In","values":["c"]}]}]}}}; print(json.dumps(j))' \
 | kubectl apply -f - >/dev/null
ready e1-affinity 2; where e1-affinity

echo; echo "### 1c. taint worker3 (zone=c) NoSchedule, then submit 3 more workers without toleration"
kubectl taint node ml-lab-worker3 dedicated=reserved:NoSchedule --overwrite >/dev/null
$GEN --name e1-taint --scheduler default --workers 3 --gpu 1 --duration 120 | kubectl apply -f - >/dev/null
ready e1-taint 3; where e1-taint
echo "(pods already on worker3 keep running: NoSchedule does not evict, NoExecute would)"
where e1-affinity

echo; echo "### 1d. GPU accounting per node (requests, not usage)"
for n in ml-lab-worker ml-lab-worker2 ml-lab-worker3; do
  printf "%-15s " $n; kubectl describe node $n | grep -E '^\s+nvidia.com/gpu' | tail -1
done

echo; echo "### 1e. the three scheduler phases, seen from one pod"
P=$(kubectl get pods -l job=e1-taint -o name | head -1)
kubectl get events --field-selector involvedObject.name=${P#pod/} -o custom-columns='REASON:.reason,FROM:.source.component,MSG:.message' --no-headers | head -3

echo; echo "### cleanup"
kubectl taint node ml-lab-worker3 dedicated- >/dev/null
kubectl delete job -l app=train --wait=true >/dev/null && echo "jobs deleted, taint removed"
