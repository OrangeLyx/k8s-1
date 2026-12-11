# Kubernetes + Volcano: ML Workload Scheduling Lab

A local lab (kind, macOS arm64) comparing the Kubernetes default scheduler with the Volcano batch scheduler for distributed-training workloads.

There is no NVIDIA GPU on the host, so each worker advertises 4 fake `nvidia.com/gpu` extended resources by patching the node status.
The scheduler counts and allocates them exactly like real GPUs; real CUDA, NCCL and GPU performance are out of scope.
(The original plan was to simulate GPUs with CPU requests, but all 3 kind nodes report the host's full 10 cores, i.e. CPU is overcommitted and results would be unreliable, so extended resources are used instead.)

## Environment (verified)
| Component | Version |
|---|---|
| Host | Apple Silicon arm64, 10 cores, 24 GB |
| Docker Desktop VM | 10 CPU, ~7.6 GB memory |
| kind / node image | v0.33.0 / Kubernetes v1.35.8 (pinned; 1.37 is not in Volcano's compatibility matrix) |
| Volcano | v1.16.1 (Helm) |
| kubectl / helm | v1.34.1 / v4.3.3 |

## Quick start
```bash
make setup     # create the cluster: 1 control-plane + 3 workers
make volcano   # install Volcano and configure fake GPUs, queues, priority classes, scheduler config
make inspect   # cluster snapshot: nodes, allocation, unhealthy pods, warning events
make clean     # delete the cluster
```

## Key findings
| Experiment | Result |
|---|---|
| Resource contention | All 12/12 GPUs requested while actual CPU usage was ~3%: the scheduler admits on **requests**, not utilization |
| Gang scheduling | Default scheduler left **6 GPUs held by a job that could not train**; Volcano held **0** and started all 4 workers in the same second |
| Bin packing | 4 pods packed onto 2 nodes, leaving a whole node free for large jobs |
| Fair share & reclaim | Team A borrowed the idle cluster; when Team B arrived, `reclaim` evicted exactly 3 pods and each queue ended at 6 GPUs |
| Priority & preemption | First run: no preemption at all; root cause was the job being blocked at **admission** (`enqueue`), so `preempt` never saw it. After tuning `overcommit-factor`, preemption completed in **7s**. Strict gang jobs are protected via `minAvailable` |
| Failure drills | OOMKilled (exit 137), CrashLoopBackOff, ImagePullBackOff, Node NotReady (47s to NotReady, pod evicted at 68s) |

## Progress
- [x] Phase 1: kind multi-node cluster
- [x] Phase 2: Volcano (fake `nvidia.com/gpu: 4` per worker; queues team-a / team-b; preempt and reclaim enabled)
- [x] Exp 1: basic scheduling
- [x] Exp 2: resource contention
- [x] Exp 3: gang scheduling
- [x] Exp 4: bin packing (observed in Exp 3B; scoring explained from source)
- [x] Exp 5: queue fair share & reclaim
- [x] Exp 6: priority & preemption
- [x] Exp 7: failure drills (OOMKilled, CrashLoopBackOff, ImagePullBackOff, Node NotReady)
- [ ] Prometheus + Grafana dashboard (scheduler metrics are already readable via the API proxy, see `scripts/queue_stats.py`)

Detailed results: [docs/experiment-results.md](docs/experiment-results.md) · Interview notes: [docs/interview-cheatsheet.md](docs/interview-cheatsheet.md) (both in Chinese)

## Workload generator
```bash
python3 workloads/generator.py --name j1 --team team-a --workers 4 --gpu 1 \
  --scheduler volcano --priority train-low --duration 300 | kubectl apply -f -
```

## Repository layout
```text
cluster/            cluster config (kind)
volcano/            queues, priority classes, scheduler config, fake-GPU script
workloads/          workload generator and job templates
experiments/        per-experiment scripts (run.sh) and real run output (output.txt)
scripts/            setup, inspect, cleanup scripts and queue-metrics parser
docs/               experiment results and interview notes
```

> Note: `experiments/*/output.txt` files are unedited output from real runs. Code comments and the docs under `docs/` are in Chinese.
