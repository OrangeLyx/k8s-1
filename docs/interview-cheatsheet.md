# 面试背诵手册：K8s + Volcano ML 调度实验

> 所有数字来自真实运行结果（`experiments/*/output.txt`、`docs/experiment-results.md`）。
> 环境：kind，K8s 1.35.8，3 个 worker，每台伪造 4 张 GPU（`nvidia.com/gpu`），共 12 张；Volcano 1.16.1。

---

## 0. 项目开场（60 秒）

> "分布式训练任务需要多个 GPU 节点**同时启动**，但 K8s 默认调度器是一个 Pod 一个 Pod 地调度。我想用实验搞清楚，批调度器 Volcano 到底解决了什么问题。
>
> 我在本地用 kind 搭了 4 节点集群，装了 Volcano。因为没有真实 GPU，我给每个节点伪造了 4 张 `nvidia.com/gpu` 扩展资源。一开始想用 CPU 模拟，但发现 kind 的 3 个节点都上报了宿主机全部的 10 核，是超卖的，结果不可靠。
>
> 然后写了一个任务生成器，用相同的任务形态对比默认调度器和 Volcano，做了 7 组实验：资源争抢、Gang、Binpack、队列公平分配、抢占和故障演练。
>
> 最有价值的发现：默认调度器让 **6 张卡被一个没法训练的任务占着**，Volcano 一张都不浪费。还有一次排障经历：抢占配了却不生效，最后发现是任务卡在了准入阶段。"

---

## 实验 1：基础调度

**结果**
| 测试 | 结果 |
|---|---|
| 3 个 1 卡 Pod，不加约束 | worker 2 个、worker2 1 个、worker3 0 个，**没有均匀分散** |
| Node Affinity `zone=c` | 2 个都在 worker3 ✅ |
| worker3 加 `NoSchedule` 污点 | 新 Pod 避开 worker3；原来在 worker3 上的 Pod **继续运行** |

**一句话理解**：调度 = **过滤 → 打分 → 绑定**。默认配置下打分只看 CPU 和内存，GPU 不参与打分。

**背诵版**
> "调度器分三步：**过滤**掉放不下的节点（资源、污点、亲和性），给剩下的节点**打分**，选最高分的节点**绑定**。我发现默认配置下打分只看 CPU 和内存，GPU 不参与，所以 3 个 GPU Pod 的分布看起来是随机的。GPU 集群要么在调度器配置里把 GPU 加入打分，要么用 Volcano 的 binpack。"

**可能追问**
- NoSchedule 和 NoExecute 的区别？→ NoSchedule 只影响**新** Pod；NoExecute 会**驱逐已经在运行的** Pod。
- 亲和性改了，已经运行的 Pod 会被迁走吗？→ 不会，`IgnoredDuringExecution`。

---

## 实验 2：资源争抢

**结果**
| 场景 | 结果 |
|---|---|
| 每台节点剩 1 张卡（共 3 张），提交 2 卡 Pod | **Pending**：`3 Insufficient nvidia.com/gpu` |
| 12/12 张卡被申请完，再提交 1 卡 Pod | **Pending** |
| 此时实际 CPU 使用率 | 每台节点只有 **2.6%～3.8%** |
| 提交 11 核的 Pod（集群共 30 核，每台 10 核） | **Pending**：`Insufficient cpu` |

**一句话理解**：调度器只看 **requests**，不看实际使用量；一个 Pod 只能放在**一台**节点上。

**背诵版**
> "调度器判断的是：节点上已有 Pod 的 requests 之和，加上新 Pod 的 requests，是否**小于等于**节点的 allocatable，**按节点、按每种资源**分别检查。它不看实际利用率。我的实验里 12 张卡全被申请了，实际 CPU 只用了 3% 左右，新任务照样 Pending。**已分配不等于在使用。**
> 另外，集群总共剩 3 张卡，却放不下一个 2 卡 Pod，因为每台只剩 1 张，这就是**碎片化**。"

**可能追问**
- requests 和 limits 的区别？→ requests 给**调度器**用（预订座位）；limits 给**运行时**用（CPU 超了被限速，内存超了被 OOMKilled）。
- 用户说"GPU 利用率才 20%，为什么任务 Pending"？→ 先 `kubectl describe pod` 看 FailedScheduling；很可能卡被申请了但没用好。长期要监控"申请多、利用率低"的任务。

---

## 实验 3：Gang 调度 ⭐ 最核心

**设计**：12 张卡，"其他团队"先占 6 张；训练任务要 4 个 worker × 2 卡，只放得下 3 个。

**结果**
| 组 | 结果 |
|---|---|
| A 默认调度器 | 3 个运行、1 个 Pending，**6 张卡被一个没法训练的任务占着** |
| B Volcano gang（minAvailable=4） | 0 个运行，**0 张卡浪费**；释放资源后 4 个 Pod **同一秒**启动 |
| C 两个任务同时提交，默认调度器 | 一个拿到 4/4，另一个拿到 2/4，**占着 4 张卡却没法训练** |
| C 两个任务同时提交，Volcano | 一个 4/4 运行，另一个**连 Pod 都没创建**，安静排队 |

**一句话理解**：要么全部启动，要么一个都不启动。

**背诵版**
> "分布式训练要所有 rank 到齐才能开始。默认调度器一个 Pod 一个 Pod 地调度，会出现部分启动。我的实验里 **6 张卡被一个根本没法训练的任务占着**。两个任务同时提交，还**可能死锁**：各拿一半，谁都启动不了。我那次没复现出完全死锁，但复现出了部分分配。
> Volcano 的 gang 调度是：在调度器内存里先给每个 Pod **试着找位置**，能放下的数量达到 minAvailable，就**一次性全部绑定**；达不到就**全部撤销**，不占用任何真实资源，下一轮再试。"

**可能追问**
- Gang 有什么副作用？→ 大任务可能**饿死**：小任务不断插队，大任务永远等不到足够多的资源同时空出来。缓解办法：优先级、资源预留、超时。

---

## 实验 4：Binpack（在实验 3B 中观察到）

**结果**：4 个 Pod 被集中放在 **2 台节点**上（worker2 × 2、worker × 2），**worker3 整台空着**。

**一句话理解**：节点越满，打分越高 → 集中摆放 → 留出整台空闲节点给大任务。

**背诵版**
> "binpack 给每台节点算'放入新 Pod 之后有多满'，越满分越高。我给 GPU 配了 5 倍于 CPU 的权重，让 GPU 优先集中使用。效果是 4 个 Pod 集中在 2 台节点上，第 3 台整台空出来，留给需要整机的大任务。默认调度器的打分方向相反，越空分越高，倾向分散。"

**可能追问**
- binpack 会搬动已经在运行的 Pod 吗？→ **不会**，只影响新 Pod。已有碎片要靠 descheduler 或等任务结束。
- K8s 原生能做 binpack 吗？→ 能，`NodeResourcesFit` 改用 `MostAllocated` 策略。

---

## 实验 5：队列公平分配

**设计**：team-a 和 team-b 权重 1:1。

**结果**
| 阶段 | team-a | team-b |
|---|---|---|
| 只有 team-a | 应得 12、占用 **12**（**借用**） | 无任务 |
| team-b 提交 | 应得降到 6，被 reclaim **驱逐 3 个 Pod**，占用 **6** | 占用 **6**，**6 秒**内全部运行 |
| team-b 结束 | 自动长回占用 12 | – |

**一句话理解**：空闲时可以借，别人需要时收回。兼顾**利用率**和**公平**。

**背诵版**
> "每个团队一个 Queue，按权重算出'应得份额'。别人空闲时可以超额借用，保证集群利用率；别人一有需求，**reclaim** 就从超额的队列里回收资源。实验里 team-a 先借用了整个集群的 12 张卡，team-b 提交后，reclaim **刚好驱逐 3 个 Pod**，两边各 6 张，team-b 6 秒内启动。team-b 结束后，team-a 又自动长了回去。
> 代价是借用的一方要能承受被驱逐，所以要做好 checkpoint。"

**可能追问**
- preempt 和 reclaim 的区别？→ preempt 在**同一个队列内**按**优先级**抢；reclaim 在**不同队列间**按**公平份额**收回。

---

## 实验 6：优先级抢占 ⭐ 排障故事

**结果**
| 轮次 | 结果 |
|---|---|
| 第一轮 | **完全没有抢占**。高优先级任务停在 Pending，**连 Pod 都没创建**。事件：`resource in cluster is overused` |
| 修复 | `overcommit-factor` 从 1.2 改成 2.0 |
| 6a 弹性任务（6 个 worker，min=3） | ✅ 高优先级任务 **7 秒**内运行；低优先级任务被抢走 2 个 Pod，剩 4 个，继续训练 |
| 6b 严格 gang（6 个 worker，min=6） | ❌ 不抢占：`queue resource quota insufficient` |

**一句话理解**：能不能被抢占，由 **minAvailable** 决定。

**背诵版（排障故事，按 STAR 讲）**
> "我配置了抢占，但高优先级任务就是不运行。
> **排查**：看到它的 PodGroup 停在 **Pending**、Pod 都没创建，说明问题不在抢占环节，而在更上游的**准入**环节。事件里写着 `resource in cluster is overused`。
> **根因**：Volcano 的抢占只处理**已经通过准入**的任务。集群满载时，准入检查拒绝了这个任务，抢占根本没机会触发。
> **修复**：调整准入的超额系数后，抢占 **7 秒**内生效。
> **进一步发现**：严格 gang 的任务不会被抢占，因为抢走一个 Pod 整个任务就训练不下去了。在 Volcano 里，**能不能被抢占是由 minAvailable 决定的**。
> **经验**：现象出现在下游，根因可能在上游，要**沿着流程往前查**。"

**可能追问**
- 真实的大模型训练被抢占前应该做什么？→ **保存 checkpoint**。Pod 被驱逐时先收到 SIGTERM，宽限期过后被 SIGKILL，宽限期要比保存 checkpoint 的时间长。
- 同步训练能只抢一个 rank 吗？→ 一般不行，NCCL 通信会让所有 rank 卡住。除非框架支持弹性伸缩（如 torchrun elastic），否则应整个任务一起抢占。

---

## 实验 7：故障演练

**结果**
| 故障 | 看到什么 | 怎么查 | 根因 |
|---|---|---|---|
| **OOMKilled** | `OOMKilled`，重启 2 次 | `describe pod` → Last State：`OOMKilled`，**Exit Code 137** | 内存超过 limits（32Mi），被系统杀掉 |
| **CrashLoopBackOff** | `Error` 和 `CrashLoopBackOff` 交替出现 | `logs --previous` → `ERROR: checkpoint not found` | 程序启动报错退出 |
| **ImagePullBackOff** | `ImagePullBackOff` | `describe pod` → `failed to pull ... NotFound` | 镜像版本号写错 |
| **Node NotReady** | 停掉 kubelet **47 秒**后 NotReady | 节点 condition：`Kubelet stopped posting node status`；自动加了 unreachable 污点 | 心跳中断 → 打污点 → **68 秒**时 Pod 被驱逐（容忍时间设为 20 秒） |

**一句话理解**：看状态 → 看事件 → 看日志 → 看节点。

**背诵版**
> "排查 Pod 问题我按四步走：`get pod` 看**现象**，`describe pod` 看**事件和上次退出原因**，`logs --previous` 看**程序日志**，`describe node` 看**节点健康**。
> 比如 Exit Code 137 基本就是 OOM；CrashLoopBackOff 一定要加 `--previous` 看上一次崩溃时的日志。
> 节点故障有个坑：默认容忍时间是 **300 秒**，GPU 节点挂了之后，训练 Pod 还会**显示 Running 约 5 分钟**，但训练其实已经卡住了。所以监控训练任务不能只看 Pod 状态，还要看训练进度，比如 step 有没有在前进。"

---

## 附 1：Volcano 和 K8s 原生的区别

> "K8s 正在原生补齐批调度能力：gang 有了 PodGroup API（需要开启 feature gate），binpack 可以通过 `MostAllocated` 配置，队列可以用 Kueue。
> Volcano 的优势是**一站式**，而且 **gang 语义贯穿全流程**：我验证过，严格 gang 任务在抢占时受保护。而按 K8s 官方文档，原生 gang 只保证**初次调度**，运行后 Pod 数可以低于 minCount。
> K8s 原生的优势是和版本同步、维护成本低。我就遇到过 Volcano 还不支持 K8s 1.37，只好降级到 1.35。
> 生产中通常两者共存：在线服务用默认调度器，训练任务用 Volcano。"

## 附 2：Pod 启动流程

> **API Server 收 → etcd 存 → Controller 建 → Scheduler 选 → kubelet 跑**
> 所有组件只和 API Server 通信，整个过程是异步的。

## 附 3：Volcano 排障

```text
kubectl get podgroup        → Pending：卡在准入（查 Queue 配额、集群总量）
                            → Inqueue：卡在分配（查 GPU 够不够、碎片化、gang 凑不齐）
kubectl describe podgroup   → 事件里会直接写原因
```

## 附 4：如实说明（被追问时诚实回答）

- 实验 3C 没有复现出**完全死锁**，只复现出部分分配。死锁是否发生取决于 Pod 交错的顺序。
- Gang 在抢占阶段的保护（实验 6）是通过**读源码**确认的，实验没能单独验证。
- K8s 原生 gang 的结论来自官方文档，没有在集群上实际测试。
- 没有做 Prometheus + Grafana 面板，调度器指标是直接从 metrics 接口读取的。
