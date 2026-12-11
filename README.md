# Kubernetes + Volcano：机器学习任务调度实验室

在本地（kind，macOS arm64）对比 Kubernetes 默认调度器和 Volcano 批调度器的实验项目。

本地没有 NVIDIA GPU，因此通过 patch 节点状态，给每个 worker 伪造了 4 张 `nvidia.com/gpu` 扩展资源。
调度器会像对待真实 GPU 一样对它计数和分配，但不涉及真实的 CUDA、NCCL 或 GPU 性能。
（最初计划用 CPU 模拟 GPU，但 kind 的 3 个节点都上报了宿主机全部的 10 核，存在超卖，实验结果不可靠，因此改用扩展资源。）

## 环境（已验证）
| 组件 | 版本 |
|---|---|
| 宿主机 | Apple Silicon arm64，10 核，24 GB |
| Docker Desktop 虚拟机 | 10 CPU，约 7.6 GB 内存 |
| kind / 节点镜像 | v0.33.0 / Kubernetes v1.35.8（固定版本；1.37 不在 Volcano 的兼容列表中） |
| Volcano | v1.16.1（Helm 安装） |
| kubectl / helm | v1.34.1 / v4.3.3 |

## 快速开始
```bash
make setup     # 创建集群：1 个控制节点 + 3 个 worker
make volcano   # 安装 Volcano，并配置伪造 GPU、队列、优先级和调度器参数
make inspect   # 查看集群快照：节点、资源分配、异常 Pod、告警事件
make clean     # 删除集群
```

## 进度
- [x] 阶段 1：kind 多节点集群
- [x] 阶段 2：Volcano（每个 worker 伪造 `nvidia.com/gpu: 4`；队列 team-a / team-b；开启 preempt 和 reclaim）
- [x] 实验 1：基础调度
- [x] 实验 2：资源争抢
- [x] 实验 3：Gang 调度
- [x] 实验 4：Binpack（在实验 3B 中观察到；打分逻辑根据源码解释）
- [x] 实验 5：队列公平分配与资源回收
- [x] 实验 6：优先级与抢占
- [x] 实验 7：故障演练（OOMKilled、CrashLoopBackOff、ImagePullBackOff、Node NotReady）
- [ ] Prometheus + Grafana 监控面板（调度器指标已可通过 API 代理读取，见 `scripts/queue_stats.py`）

实验结果：[docs/experiment-results.md](docs/experiment-results.md) · 面试背诵手册：[docs/interview-cheatsheet.md](docs/interview-cheatsheet.md)

## 任务生成器
```bash
python3 workloads/generator.py --name j1 --team team-a --workers 4 --gpu 1 \
  --scheduler volcano --priority train-low --duration 300 | kubectl apply -f -
```

## 目录结构
```text
cluster/            集群配置（kind）
volcano/            队列、优先级、调度器配置、伪造 GPU 的脚本
workloads/          任务生成器和任务模板
experiments/        每个实验的脚本（run.sh）和真实运行输出（output.txt）
scripts/            搭建、检查、清理脚本，以及队列指标解析
docs/               实验结果和面试背诵手册
```

> 说明：`experiments/*/output.txt` 是真实的运行输出，保留原样（英文）；脚本中打印的提示文字也保持英文，以便和输出文件对应。
