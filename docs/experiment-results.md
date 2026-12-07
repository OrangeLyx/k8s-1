# Experiment Results

All outputs below are copied from real runs (`experiments/*/output.txt`).
Cluster: Kind, K8s 1.35.8, 3 workers, each `cpu: 10`, `nvidia.com/gpu: 4` (fake extended resource).

---

## Exp 1: Default scheduler basics (`experiments/01-basic-scheduling`)

| Case | Expected | Actual |
|---|---|---|
| 1a. 3 x 1-GPU pods, no constraints | spread across 3 nodes | worker x2, worker2 x1, worker3 x0 |
| 1b. required nodeAffinity `zone=c` | both on worker3 | both on worker3 ✅ |
| 1c. taint worker3 `NoSchedule`, no toleration | avoid worker3; existing pods stay | new pods on worker/worker2; 1b pods kept running on worker3 ✅ |
| 1e. events | `Scheduled` then kubelet `Pulled/Created` | ✅ |

**Root cause / notes**
- 1a was *not* evenly spread. Default scoring (`NodeResourcesFit` LeastAllocated, `NodeResourcesBalancedAllocation`) scores **cpu and memory only** by default; the extended resource `nvidia.com/gpu` is filtered on but not scored. Each pod asks 100m of 10 CPUs, so node scores are nearly tied and ties are broken randomly. To spread/pack by GPU you configure `scoringStrategy.resources` in the scheduler profile, or use Volcano binpack.
- Scheduling = **Filter** (can this node run it? resources, affinity, taints) → **Score** (which feasible node is best?) → **Bind** (write `spec.nodeName`; kubelet on that node then starts the container).
- `NoSchedule` only affects new placements; `NoExecute` would also evict running pods without a matching toleration.
- `requiredDuringSchedulingIgnoredDuringExecution`: label changes after placement do not move pods.

## Exp 2: Resource contention (`experiments/02-resource-contention`)

| Case | State | Result | Scheduler message |
|---|---|---|---|
| 2a | 3 x 3-GPU pods | one per node, 1 GPU free on each | – |
| 2b | 1 x 2-GPU pod, **3 GPUs free in total** | **Pending** | `3 Insufficient nvidia.com/gpu` |
| 2c | 3 x 1-GPU pods | all Running, 12/12 GPUs allocated | – |
| 2d | 1 more 1-GPU pod | **Pending** | `3 Insufficient nvidia.com/gpu ... No preemption victims found` |
| 2e | real usage of the "full" cluster | each node container ~2.6–3.8% of one core, ~210 MiB | requested GPU 4/4 on every node |
| 2f | 1 pod asking 11 CPU (cluster total 30) | **Pending** | `3 Insufficient cpu` |

**Answers**
1. *Why Pending while utilization is ~3%?* The scheduler admits on **requests vs allocatable**, never on live usage. The pods hold 12/12 GPUs while sleeping, so the cluster is *fully allocated* but almost *idle*. Allocation ≠ utilization.
2. *Requests or usage?* Requests. (Limits are enforced at runtime by the kubelet/cgroups: CPU over limit is throttled, memory over limit is OOM-killed.)
3. *Why does a job not fit when the cluster total is enough?* A pod must fit on **one** node. 2b: 3 free GPUs spread as 1+1+1 cannot host a 2-GPU pod (**fragmentation**). 2f: 30 CPUs in total but max 10 per node.
- `1 node(s) had untolerated taint(s)` = the control-plane node (`node-role.kubernetes.io/control-plane:NoSchedule`).
- `No preemption victims found`: all pods had equal (zero) priority, so default-scheduler preemption had nothing lower to evict.

**Mitigation ideas (to be tested in Exp 3–6)**: bin packing to keep whole nodes free for big jobs; gang scheduling so a partially placed job does not hold GPUs; queues/quotas so one team cannot fill the cluster; priority + preemption for urgent jobs.
