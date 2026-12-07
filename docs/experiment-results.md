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

## Exp 3: Gang scheduling (`experiments/03-gang-scheduling`)

Training job = 4 workers x 2 GPU (8 GPU). A blocker job (3 x 2 GPU) leaves room for exactly 3 workers.

| Case | Expected | Actual |
|---|---|---|
| A. default scheduler + blocker | 3 Running, 1 Pending, GPUs held | 3 Running / 1 Pending; **6 GPUs held by a job that cannot train** (cluster 12/12 allocated) ✅ |
| A. release blocker | last worker starts | all 4 Running after 4s |
| B. Volcano gang + blocker | 0 bound, wait | 0 Running, **0 GPUs held**; PodGroup `Inqueue`, condition `Unschedulable / NotEnoughResources: 1 Pending, 3 Pipelined, 4 minAvailable` ✅ |
| B. release blocker | all 4 start together | all 4 Running after 4s, **identical startTime**, packed on 2 nodes (binpack) ✅ |
| C. two 4x2 jobs, default | possible deadlock (e.g. 3+3) | **no deadlock this run**: dx got 4/4, dy got 2/4 (2 Pending) and holds 4 GPUs it cannot use |
| C. two 4x2 jobs, Volcano | one runs, the other waits whole | vx 4/4 Running; vy PodGroup **`Pending`, 0 pods created** |

**Root cause / notes**
- Default kube-scheduler schedules **pod by pod**; it has no notion that 4 pods belong to one job. Partial placement holds GPUs while the job (which needs every rank for NCCL/rendezvous) cannot make progress.
- C is **race-dependent**: pods of both jobs are interleaved in one scheduling queue. This run dx happened to place all 4 first; a 3+3 split would be a true deadlock (both jobs stuck forever, 12/12 GPUs allocated, 0 training). Even here dy's 2 running pods hold 4 GPUs for nothing.
- Volcano's gang plugin: in the `allocate` action, tasks are placed tentatively (`Pipelined` = reserved in the session, not bound). The job is only **committed (bound)** if `ready tasks >= minAvailable`; otherwise the whole statement is **discarded**, so nothing is bound.
- PodGroup phases: `Pending` (not admitted by `enqueue`, **pods not even created**) → `Inqueue` (admitted, pods created, waiting for `allocate`) → `Running`.
- Why B's PodGroup was admitted (Inqueue) with only 6 free GPUs but C's vy was not (Pending) with 4 free: consistent with the `overcommit` plugin admitting when `minResources <= total x 1.2 (default factor) - used`: B: 14.4 - 6 = 8.4 >= 8 → admit; C: 14.4 - 8 = 6.4 < 8 → hold.
- Gang solves "all or nothing" but not starvation: a large gang job can wait forever behind a stream of small jobs. Mitigations: priority, queue reservation / backfill policies, job timeouts.

## Exp 6: Priority & preemption (`experiments/06-preemption`)

Low-priority vcjob (6 x 2 GPU, `train-low`) fills 12/12 GPUs in queue team-a; then a high-priority vcjob (2 x 2 GPU, `train-high`, minAvailable 2) is submitted to the same queue.

### Run 1 (`output-before-fix.txt`): no preemption at all
- Symptom: high job PodGroup stuck `Pending`, **0 pods created**, no Evict events, in both 6a and 6b.
- Event: `resource in cluster is overused: overused nvidia.com/gpu`.
- Root cause: `preempt` only acts on jobs already admitted (`Inqueue`). The `enqueue` action asks every plugin's JobEnqueueableFn; `overcommit` (`overcommit.go:91`) admits only if `minResources <= total x factor - used` = 12 x 1.2 - 12 = 2.4 < 4 GPUs. The preemptor never entered the queue, so there was nothing to preempt *for*.
- Fix: `overcommit-factor: 2.0` in `volcano/scheduler-config.yaml` (24 - 12 = 12 >= 4). Hot-reloaded, no restart.

### Run 2 (`output.txt`), after fix

| Case | Low job | Result |
|---|---|---|
| 6a | elastic, minAvailable=3 | ✅ **preempted**: high job fully Running after **7s**; event `Evict: Pod is evicted, because of preempt`; low job 6 → 4 Running (+2 recreated Pending), still >= minAvailable so it keeps training |
| 6b | strict gang, minAvailable=6 | ❌ not preempted; high PodGroup `Pending`, event `queue resource quota insufficient` |
| 6c | 6b + queue capability 24 | ❌ same as 6b (test design flaw, see below) |

### Root cause analysis
- **Layer 1, admission (`proportion.go:435`)**: `minReq + allocated + inqueue - elastic <= realCapability`. `elastic` = resources a job holds above its minAvailable (the part that may be taken away).
  6a: 4 + 12 - 6 = 10 <= 12 → admit. 6b: 4 + 12 - 0 = 16 > 12 → reject.
- **6c flaw**: `realCapability = min(capability, cluster total - other queues' guarantee)` (`proportion.go:137-142`), so raising capability above 12 changes nothing. Gang's own protection could not be isolated by experiment.
- **Layer 2, victim selection (`gang.go:113-118`, source-level evidence)**: a task is a victim only while `job ready tasks > MinAvailable`. A strict gang (min = replicas) never loses a pod to preemption, because losing one would break the whole job and waste every GPU it holds.
- Takeaway: in Volcano, **preemptibility is designed through minAvailable**. Elastic jobs (min < replicas) donate their surplus; strict gangs are protected and the urgent job waits.

### Production notes
- Evicted pods get SIGTERM, then SIGKILL after `terminationGracePeriodSeconds` (2s here). Real LLM jobs must checkpoint on SIGTERM or periodically, and the grace period must cover the checkpoint write time; otherwise all progress since the last checkpoint is lost.
- Preempting **one rank** of a synchronous data-parallel job usually stalls all ranks (NCCL collective hangs). Elastic preemption only makes sense for frameworks that can shrink (e.g. torchrun elastic / Horovod elastic); otherwise preempt whole jobs.

## Exp 5: Queue fair share & reclaim (`experiments/05-fair-share`)

Queues team-a / team-b, weight 1:1, `reclaimable: true`. Numbers below are from Volcano scheduler metrics
(`volcano_queue_{request,deserved,allocated}_scalar_resources`, values in milli-units: 12000 = 12 GPUs),
read through the API server service proxy and parsed by `scripts/queue_stats.py`.

| Step | team-a (elastic 6x2, min 2) | team-b (strict 3x2, min 3) |
|---|---|---|
| 1. team-a alone | request 12, **deserved 12**, allocated 12 (borrows the idle half) | request 0 |
| 2. team-b submits | deserved drops to **6**; 3 pods evicted by `reclaim`; allocated **6** | request 6, deserved 6, allocated **6**, fully Running after **6s** |
| 3. team-b deleted | grows back to 6 Running, allocated 12 | – |

Events (this run, 06:07:39): `Evict ... Pod is evicted, because of reclaim` x3 on e5-a workers + PodGroup event `reclaim`.
(Events at 06:07:01 are from an earlier run whose metrics print failed; events outlive pods with the same names.)

**Root cause / mechanism**
- `proportion` computes each queue's **deserved** share by weight, capped by the queue's request: alone, team-a deserves all it asks for (12); once team-b has demand, 12 GPUs split 1:1 → 6 / 6.
- `reclaim` action: for a queue *below* deserved with pending work (team-b), evict tasks from queues *above* deserved (team-a) that are `reclaimable`. It stopped at exactly 3 evictions = team-a back to its deserved 6.
- Victims also pass gang's check (`ready > minAvailable`): team-a had 6 ready, min 2, so up to 4 could be taken; reclaim only needed 3. A strict-gang team-a job would not have been reclaimable (same protection as Exp 6b).
- `preempt` (Exp 6) = **within** a queue, by priority. `reclaim` (Exp 5) = **across** queues, by fair share. Both evict; neither migrates.
- Fairness vs utilization: borrowing (step 1, 3) keeps the cluster at 12/12 when others are idle; reclaim restores fairness when they return. The cost is churn for the borrower, which must tolerate eviction (checkpointing / elastic training). Queues that cannot tolerate it should run inside `guarantee` or set `reclaimable: false`.
- Caveat: team-b `deserved=6` is also reported in steps 1 and 3 while its request is 0; this is probably a stale gauge (not recomputed for queues without jobs). Not verified.

## Exp 7: Failure drills (`experiments/07-failure-recovery`)

| Fault | How injected | Symptom (`kubectl get pod`) | Key evidence | Root cause → Mitigation → Prevention |
|---|---|---|---|---|
| OOMKilled | limit 32Mi, `dd bs=64M` | `OOMKilled`, restarts 2 | `describe` Last State: `Reason: OOMKilled, Exit Code: 137` (128+SIGKILL) | process exceeded **memory limit**, kernel cgroup OOM killer → raise limit / fix memory use → right-size from usage metrics, alert on OOM events |
| CrashLoopBackOff | app `exit 1` | `Error` ↔ `CrashLoopBackOff` (alternates) | `logs --previous`: `ERROR: checkpoint not found`; exitCode 1 | app bug/config (missing checkpoint) → fix path/config → validate inputs, readiness checks. Use `--previous`: the current container may not have logged yet |
| ImagePullBackOff | `busybox:no-such-tag-123` | `ImagePullBackOff` | event: `failed to pull ... NotFound` | wrong tag (other causes: private registry auth, rate limits) → fix image → pin images by digest, pre-pull large training images |
| Node NotReady | `systemctl stop kubelet` on worker3 | node `NotReady` after **47s** | condition `Unknown / NodeStatusUnknown: Kubelet stopped posting node status`; taints `node.kubernetes.io/unreachable:NoSchedule,NoExecute` | heartbeat lost → node-lifecycle controller taints node → pod with `tolerationSeconds: 20` evicted at **68s** (`TaintManagerEviction`) → restart kubelet, node Ready again; fake GPU capacity survived |

Notes
- Detection order matters: `get pod` (symptom) → `describe pod` (events, last state) → `logs --previous` (app) → `describe node` (node conditions/taints).
- The first CrashLoop sample hit the `Error` phase of the cycle and `logs --previous` failed during the restart; a rerun sampled during back-off got the logs. Back-off grows exponentially (10s, 20s, ... up to 5 min).
- Default `tolerationSeconds` for unreachable/not-ready is **300s**: a dead GPU node keeps its pods "Running" for ~5 min + grace period. For training this means a hung job; detect via node conditions + job heartbeat/step metrics, not pod phase.
- Stopping kubelet ≠ node down: containers kept running on worker3 while the control plane saw it as unreachable. In real clusters this split-brain is why fencing / careful eviction matters for stateful or GPU jobs.
