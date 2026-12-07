# Kubernetes + Volcano: ML Workload Scheduling Lab

Local lab (Kind, macOS arm64) for experimenting with Kubernetes default scheduling vs. Volcano batch scheduling.
CPU requests stand in for GPUs (no NVIDIA hardware locally).

## Environment (verified)
| Component | Version |
|---|---|
| Host | Apple Silicon arm64, 10 cores, 24 GB |
| Docker Desktop VM | 10 CPU, ~7.6 GB |
| kind / node image | v0.33.0 / Kubernetes v1.35.8 (pinned; 1.37 not in Volcano compat matrix) |
| Volcano | v1.16.1 (Helm) |
| kubectl / helm | v1.34.1 / v4.3.3 |

## Quick start
```bash
make setup     # create 1 control-plane + 3 worker cluster
make volcano   # install Volcano + fake GPUs + queues + priority classes + scheduler config
make inspect   # snapshot of nodes, allocation, failing pods, warnings
make clean     # delete the cluster
```

## Progress
- [x] Phase 1: Kind multi-node cluster
- [x] Phase 2: Volcano (fake `nvidia.com/gpu: 4` per worker, queues team-a/team-b, preempt+reclaim enabled)
- [x] Exp 1: basic scheduling
- [x] Exp 2: resource contention
- [x] Exp 3: gang scheduling
- [x] Exp 4: bin packing (observed in Exp 3B; scoring explained from source)
- [x] Exp 5: queue fair share & reclaim
- [x] Exp 6: priority & preemption
- [x] Exp 7: failure drills (OOMKilled, CrashLoopBackOff, ImagePullBackOff, Node NotReady)
- [ ] Prometheus + Grafana dashboard (scheduler metrics already readable via API proxy, see `scripts/queue_stats.py`)

Results: [docs/experiment-results.md](docs/experiment-results.md) · Interview prep: [docs/interview-cheatsheet.md](docs/interview-cheatsheet.md)

## Workload generator
```bash
python3 workloads/generator.py --name j1 --team team-a --workers 4 --gpu 1 \
  --scheduler volcano --priority train-low --duration 300 | kubectl apply -f -
```
