#!/usr/bin/env bash
# Exp 2: why pods stay Pending. Cluster = 3 workers x 4 fake GPUs = 12 GPUs, 10 CPU allocatable per node.
set -uo pipefail
cd "$(dirname "$0")/../.."
GEN="python3 workloads/generator.py"
count() { until [ "$(kubectl get pods -l job=$1 --no-headers 2>/dev/null | wc -l)" -ge "$2" ]; do sleep 1; done; }
ready() { count $1 $2; kubectl wait --for=condition=Ready pod -l job=$1 --timeout=60s >/dev/null; }
where() { kubectl get pods -l "job=$1" -o custom-columns='POD:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName' --no-headers | sort; }
why()   { sleep 3; P=$(kubectl get pods -l job=$1 -o jsonpath='{.items[0].metadata.name}')
          kubectl get events --field-selector involvedObject.name=$P,reason=FailedScheduling -o jsonpath='{.items[-1:].message}{"\n"}'; }
gpus()  { for n in ml-lab-worker ml-lab-worker2 ml-lab-worker3; do
            printf "  %-15s gpu requested/alloc: %s/4\n" $n "$(kubectl describe node $n | awk '/Allocated resources/,0' | awk '$1=="nvidia.com/gpu"{print $2}')"; done; }

echo "### 2a. fill: 3 workers x 3 GPU (only one 3-GPU pod fits per 4-GPU node)"
$GEN --name e2-fill --scheduler default --workers 3 --gpu 3 --duration 600 | kubectl apply -f - >/dev/null
ready e2-fill 3; where e2-fill; gpus
echo "  -> free GPUs in cluster: 3 (1 per node)"

echo; echo "### 2b. fragmentation: 1 worker x 2 GPU while 3 GPUs are free"
$GEN --name e2-big --scheduler default --workers 1 --gpu 2 --duration 600 | kubectl apply -f - >/dev/null
count e2-big 1; where e2-big; echo -n "  FailedScheduling: "; why e2-big

echo; echo "### 2c. same 3 free GPUs, but as 3 x 1-GPU pods -> fits"
$GEN --name e2-small --scheduler default --workers 3 --gpu 1 --duration 600 | kubectl apply -f - >/dev/null
ready e2-small 3; where e2-small; gpus

echo; echo "### 2d. cluster full on requests: one more 1-GPU pod"
$GEN --name e2-more --scheduler default --workers 1 --gpu 1 --duration 600 | kubectl apply -f - >/dev/null
count e2-more 1; where e2-more; echo -n "  FailedScheduling: "; why e2-more

echo; echo "### 2e. actual utilization of the 'full' cluster (docker stats on node containers)"
docker stats --no-stream --format '  {{.Name}}\tCPU {{.CPUPerc}}\tMEM {{.MemUsage}}' ml-lab-worker ml-lab-worker2 ml-lab-worker3
echo "  vs requested CPU per node:"; for n in ml-lab-worker ml-lab-worker2 ml-lab-worker3; do
  printf "  %-15s %s\n" $n "$(kubectl describe node $n | awk '/Allocated resources/,0' | awk '$1=="cpu"{print $2, $3}')"; done

echo; echo "### 2f. CPU: one pod asking 11 CPU (cluster total allocatable = 30, max per node = 10)"
$GEN --name e2-cpu --scheduler default --workers 1 --gpu 0 --cpu 11 --duration 600 | kubectl apply -f - >/dev/null
count e2-cpu 1; where e2-cpu; echo -n "  FailedScheduling: "; why e2-cpu

echo; echo "### cleanup"; kubectl delete job -l app=train --wait=true >/dev/null && echo "jobs deleted"
