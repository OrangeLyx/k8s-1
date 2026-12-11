#!/usr/bin/env bash
# 集群快照：节点、可分配量与已申请量、未正常运行的 Pod、最近的告警事件。
set -uo pipefail
kubectl get nodes -L pool,zone
echo; echo "== Allocated resources per worker =="
for n in $(kubectl get nodes -l pool=train -o name); do
  echo "-- ${n#node/}"; kubectl describe "$n" | sed -n '/Allocated resources/,/Events/p' | sed -n '4,6p'
done
echo; echo "== Pods not Running/Succeeded =="
kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
echo; echo "== Recent warning events =="
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -10
