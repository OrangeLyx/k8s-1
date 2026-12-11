# 实验结果

以下所有数据都来自真实运行（`experiments/*/output.txt`）。
集群：kind，K8s 1.35.8，3 个 worker，每台 `cpu: 10`、`nvidia.com/gpu: 4`（伪造的扩展资源）。

---

## 实验 1：默认调度器基础（`experiments/01-basic-scheduling`）

| 测试 | 预期 | 实际 |
|---|---|---|
| 1a. 3 个 1 卡 Pod，不加约束 | 分散到 3 台节点 | worker 2 个，worker2 1 个，worker3 0 个 |
| 1b. 必须满足节点亲和性 `zone=c` | 都在 worker3 | 都在 worker3 ✅ |
| 1c. 给 worker3 打 `NoSchedule` 污点，Pod 不带容忍 | 新 Pod 避开 worker3；已有 Pod 不受影响 | 新 Pod 在 worker / worker2；1b 的 Pod 继续在 worker3 上运行 ✅ |
| 1e. 事件 | 先 `Scheduled`，再由 kubelet `Pulled/Created` | ✅ |

**根因 / 说明**
- 1a **没有**均匀分散。默认打分插件（`NodeResourcesFit` 的 LeastAllocated 策略、`NodeResourcesBalancedAllocation`）在默认配置下**只对 CPU 和内存打分**；扩展资源 `nvidia.com/gpu` 只参与过滤，不参与打分。每个 Pod 只申请 10 核中的 100m，各节点得分几乎相同，平分时随机选择。如果要按 GPU 分散或集中摆放，需要在调度器配置的 `scoringStrategy.resources` 中加入 GPU，或者使用 Volcano 的 binpack。
- 调度 = **过滤**（这台节点能不能运行？资源、亲和性、污点）→ **打分**（能运行的节点里哪台最好？）→ **绑定**（写入 `spec.nodeName`，随后由该节点的 kubelet 启动容器）。
- `NoSchedule` 只影响新的调度；`NoExecute` 还会驱逐已在运行、但没有对应容忍的 Pod。
- `requiredDuringSchedulingIgnoredDuringExecution`：调度完成后节点标签变化，不会迁移 Pod。

## 实验 2：资源争抢（`experiments/02-resource-contention`）

| 测试 | 状态 | 结果 | 调度器信息 |
|---|---|---|---|
| 2a | 3 个 3 卡 Pod | 每台节点一个，各剩 1 张卡 | – |
| 2b | 1 个 2 卡 Pod，**集群共剩 3 张卡** | **Pending** | `3 Insufficient nvidia.com/gpu` |
| 2c | 3 个 1 卡 Pod | 全部 Running，12/12 张卡被分配 | – |
| 2d | 再提交 1 个 1 卡 Pod | **Pending** | `3 Insufficient nvidia.com/gpu ... No preemption victims found` |
| 2e | "已满"集群的实际使用量 | 每个节点容器约占 1 核的 2.6%～3.8%，内存约 210 MiB | 每台节点 GPU 申请量 4/4 |
| 2f | 1 个申请 11 核的 Pod（集群共 30 核） | **Pending** | `3 Insufficient cpu` |

**问题解答**
1. **为什么利用率只有约 3%，任务仍然 Pending？** 调度器根据 **requests 与 allocatable** 决定能否放置，从不看实时使用量。这些 Pod 在 sleep，但占着 12/12 张卡，所以集群是**完全分配**的，却几乎**空闲**。已分配 ≠ 在使用。
2. **调度依据 requests 还是实际使用量？** requests。（limits 在运行时由 kubelet 和 cgroup 强制执行：CPU 超过 limits 会被限速，内存超过 limits 会被 OOM 杀掉。）
3. **为什么集群总量够，单个任务却放不下？** 一个 Pod 必须放在**一台**节点上。2b：剩下的 3 张卡分布为 1+1+1，放不下 2 卡 Pod（**碎片化**）。2f：集群共 30 核，但每台最多 10 核。
- `1 node(s) had untolerated taint(s)` 指的是控制节点（带有 `node-role.kubernetes.io/control-plane:NoSchedule` 污点）。
- `No preemption victims found`：所有 Pod 优先级相同（都为 0），默认调度器的抢占找不到更低优先级的 Pod 可以驱逐。

**缓解思路（在实验 3～6 中验证）**：用 binpack 为大任务保留整台空闲节点；用 gang 调度避免部分启动的任务占着 GPU；用队列和配额防止某个团队占满集群；用优先级和抢占保障紧急任务。

## 实验 3：Gang 调度（`experiments/03-gang-scheduling`）

训练任务 = 4 个 worker × 2 卡（共 8 卡）。一个占位任务（3 × 2 卡）先占用资源，剩余空间正好只能放 3 个 worker。

| 测试 | 预期 | 实际 |
|---|---|---|
| A. 默认调度器 + 占位任务 | 3 个 Running，1 个 Pending，占着 GPU | 3 个 Running / 1 个 Pending；**6 张卡被一个没法训练的任务占着**（集群 12/12 已分配）✅ |
| A. 释放占位任务 | 最后一个 worker 启动 | 4 秒后 4 个全部 Running |
| B. Volcano gang + 占位任务 | 一个都不绑定，等待 | 0 个 Running，**占用 0 张卡**；PodGroup 处于 `Inqueue`，状态条件为 `Unschedulable / NotEnoughResources: 1 Pending, 3 Pipelined, 4 minAvailable` ✅ |
| B. 释放占位任务 | 4 个同时启动 | 4 秒后 4 个全部 Running，**启动时间完全相同**，集中在 2 台节点上（binpack）✅ |
| C. 两个 4×2 任务，默认调度器 | 可能死锁（例如各拿 3 个） | **本次未死锁**：dx 拿到 4/4，dy 拿到 2/4（2 个 Pending），占着 4 张卡却用不上 |
| C. 两个 4×2 任务，Volcano | 一个运行，另一个整体等待 | vx 4/4 Running；vy 的 PodGroup 停在 **`Pending`，没有创建任何 Pod** |

**根因 / 说明**
- 默认的 kube-scheduler **逐个 Pod** 调度，不知道这 4 个 Pod 属于同一个任务。部分启动会占着 GPU，而任务需要所有 rank 到齐（NCCL / rendezvous）才能开始训练。
- C 的结果**取决于调度顺序**：两个任务的 Pod 在同一个调度队列里交错。本次 dx 碰巧先放完了 4 个；如果各拿 3 个，就是真正的死锁（两个任务永远卡住，12/12 张卡被分配，没有任何训练在进行）。即便本次没有死锁，dy 的 2 个运行中的 Pod 也白白占着 4 张卡。
- Volcano 的 gang 插件：在 `allocate` 动作中，Pod 先被**试探性**地放置（`Pipelined` = 在本轮调度中预留，并未绑定）。只有当 `就绪的 Pod 数 >= minAvailable` 时才**提交（绑定）**；否则整组预留**全部撤销**，什么都不绑定。
- PodGroup 的阶段：`Pending`（未通过 `enqueue` 准入，**连 Pod 都没有创建**）→ `Inqueue`（已准入，Pod 已创建，等待 `allocate`）→ `Running`。
- 为什么 B 的 PodGroup 在只剩 6 张卡时被准入（Inqueue），而 C 的 vy 在剩 4 张卡时没有被准入（Pending）：这与 `overcommit` 插件的准入条件 `minResources <= 总量 × 1.2（默认系数）- 已用` 一致。B：14.4 - 6 = 8.4 >= 8 → 准入；C：14.4 - 8 = 6.4 < 8 → 拒绝。
- Gang 解决了"全有或全无"，但没有解决**饿死**：大的 gang 任务可能被源源不断的小任务挡住，永远等不到资源。缓解办法：优先级、队列预留或 backfill 策略、任务超时。

## 实验 5：队列公平分配与资源回收（`experiments/05-fair-share`）

队列 team-a / team-b，权重 1:1，`reclaimable: true`。以下数字来自 Volcano 调度器指标
（`volcano_queue_{request,deserved,allocated}_scalar_resources`，单位为千分之一：12000 = 12 张卡），
通过 API Server 的服务代理读取，由 `scripts/queue_stats.py` 解析。

| 阶段 | team-a（弹性任务 6×2，min 2） | team-b（严格 gang 3×2，min 3） |
|---|---|---|
| 1. 只有 team-a | 申请 12，**应得 12**，占用 12（借用了空闲的另一半） | 申请 0 |
| 2. team-b 提交 | 应得降为 **6**；`reclaim` 驱逐 3 个 Pod；占用 **6** | 申请 6，应得 6，占用 **6**，**6 秒**后全部 Running |
| 3. 删除 team-b 的任务 | 重新长回 6 个 Running，占用 12 | – |

事件（本次运行，06:07:39）：e5-a 的 3 个 worker 出现 `Evict ... Pod is evicted, because of reclaim`，PodGroup 出现 `reclaim` 事件。
（06:07:01 的事件来自前一次运行，那次打印指标的代码出错；同名 Pod 的事件会保留一段时间。）

**根因 / 机制**
- `proportion` 按权重计算每个队列的**应得份额（deserved）**，并以该队列的申请量为上限：只有 team-a 时，它应得全部申请（12）；team-b 有需求后，12 张卡按 1:1 分为 6 / 6。
- `reclaim` 动作：对于**低于**应得份额且有待调度任务的队列（team-b），从**高于**应得份额且允许回收（`reclaimable`）的队列（team-a）中驱逐 Pod。它正好在驱逐 3 个后停止，team-a 回到应得的 6。
- 被驱逐的 Pod 还要通过 gang 的检查（`就绪数 > minAvailable`）：team-a 有 6 个就绪，min 为 2，最多可拿走 4 个；reclaim 只需要 3 个。如果 team-a 是严格 gang 任务，就不会被回收（与实验 6b 的保护相同）。
- `preempt`（实验 6）= 在**同一个队列内**，按优先级。`reclaim`（实验 5）= 在**不同队列之间**，按公平份额。两者都是驱逐，都不会迁移 Pod。
- 公平与利用率的平衡：借用（阶段 1、3）让集群在别人空闲时保持 12/12 满载；别人回来时，reclaim 恢复公平。代价是借用方会被驱逐，必须能承受（checkpoint / 弹性训练）。不能承受驱逐的任务，应在 `guarantee`（保障额度）内运行，或设置 `reclaimable: false`。
- 注意：在阶段 1 和 3，team-b 的申请量为 0，指标却仍显示 `deserved=6`。这可能是指标没有刷新（没有任务的队列不会重新计算），未经验证。

## 实验 6：优先级与抢占（`experiments/06-preemption`）

低优先级 vcjob（6 × 2 卡，`train-low`）在队列 team-a 中占满 12/12 张卡；然后向同一个队列提交一个高优先级 vcjob（2 × 2 卡，`train-high`，minAvailable 2）。

### 第一轮（`output-before-fix.txt`）：完全没有抢占
- 现象：6a 和 6b 中，高优先级任务的 PodGroup 都停在 `Pending`，**没有创建任何 Pod**，也没有 Evict 事件。
- 事件：`resource in cluster is overused: overused nvidia.com/gpu`。
- 根因：`preempt` 只处理已经准入（`Inqueue`）的任务。`enqueue` 动作会询问每个插件的准入函数（JobEnqueueableFn）；`overcommit`（`overcommit.go:91`）只在 `minResources <= 总量 × 系数 - 已用` 时准入，即 12 × 1.2 - 12 = 2.4 < 4 张卡。抢占发起方根本没进入队列，所以抢占无从发生。
- 修复：在 `volcano/scheduler-config.yaml` 中设置 `overcommit-factor: 2.0`（24 - 12 = 12 >= 4）。配置热加载，无需重启。

### 第二轮（`output.txt`），修复后

| 测试 | 低优先级任务 | 结果 |
|---|---|---|
| 6a | 弹性任务，minAvailable=3 | ✅ **抢占成功**：高优先级任务 **7 秒**后全部 Running；事件 `Evict: Pod is evicted, because of preempt`；低优先级任务从 6 个 Running 变为 4 个（另有 2 个重新创建的 Pod 处于 Pending），仍 >= minAvailable，继续训练 |
| 6b | 严格 gang，minAvailable=6 | ❌ 没有抢占；高优先级 PodGroup 停在 `Pending`，事件 `queue resource quota insufficient` |
| 6c | 6b + 队列容量上限调为 24 | ❌ 与 6b 相同（实验设计有误，见下） |

### 根因分析
- **第 1 层，准入（`proportion.go:435`）**：`minReq + 已分配 + 排队中 - elastic <= realCapability`。`elastic` = 任务超出 minAvailable 的那部分资源（可以被拿走的部分）。
  6a：4 + 12 - 6 = 10 <= 12 → 准入。6b：4 + 12 - 0 = 16 > 12 → 拒绝。
- **6c 的设计问题**：`realCapability = min(capability, 集群总量 - 其他队列的保障额度)`（`proportion.go:137-142`），因此把 capability 调到 12 以上没有任何作用。gang 自身的保护无法通过实验单独验证。
- **第 2 层，选择被驱逐者（`gang.go:113-118`，源码层面的证据）**：只有当 `任务的就绪 Pod 数 > MinAvailable` 时，才能从中选出被驱逐的 Pod。严格 gang（min = replicas）不会因抢占失去任何 Pod，因为少一个就会让整个任务瘫痪，浪费它占用的所有 GPU。
- 结论：在 Volcano 中，**能否被抢占是通过 minAvailable 来设计的**。弹性任务（min < replicas）会让出多余的部分；严格 gang 受到保护，紧急任务只能等待。

### 生产环境注意事项
- 被驱逐的 Pod 先收到 SIGTERM，在 `terminationGracePeriodSeconds`（本实验为 2 秒）之后收到 SIGKILL。真实的大模型训练任务必须在收到 SIGTERM 时或定期保存 checkpoint，并且宽限期要覆盖保存 checkpoint 的时间，否则上次保存之后的进度会全部丢失。
- 对同步数据并行任务，抢占**其中一个 rank** 通常会让所有 rank 卡住（NCCL 集合通信挂起）。只有支持缩容的框架（如 torchrun elastic / Horovod elastic）才适合部分抢占，否则应整个任务一起抢占。

## 实验 7：故障演练（`experiments/07-failure-recovery`）

| 故障 | 制造方式 | 现象（`kubectl get pod`） | 关键证据 | 根因 → 缓解 → 预防 |
|---|---|---|---|---|
| OOMKilled | limits 32Mi，执行 `dd bs=64M` | `OOMKilled`，重启 2 次 | `describe` 的 Last State：`Reason: OOMKilled, Exit Code: 137`（128 + SIGKILL） | 进程超出**内存 limits**，被内核 cgroup 的 OOM killer 杀掉 → 提高 limits 或修复内存使用 → 根据使用量指标合理设置 limits，对 OOM 事件告警 |
| CrashLoopBackOff | 程序 `exit 1` | `Error` 和 `CrashLoopBackOff` 交替出现 | `logs --previous`：`ERROR: checkpoint not found`；退出码 1 | 程序错误或配置问题（缺少 checkpoint）→ 修正路径或配置 → 校验输入，配置就绪检查。要用 `--previous`：当前容器可能还没输出日志 |
| ImagePullBackOff | `busybox:no-such-tag-123` | `ImagePullBackOff` | 事件：`failed to pull ... NotFound` | 镜像标签错误（其他原因：私有仓库认证、拉取限流）→ 修正镜像 → 用 digest 固定镜像，预先拉取大的训练镜像 |
| Node NotReady | 在 worker3 上执行 `systemctl stop kubelet` | **47 秒**后节点变为 `NotReady` | 节点状态 `Unknown / NodeStatusUnknown: Kubelet stopped posting node status`；污点 `node.kubernetes.io/unreachable:NoSchedule,NoExecute` | 心跳中断 → 节点生命周期控制器给节点打污点 → 设置了 `tolerationSeconds: 20` 的 Pod 在 **68 秒**时被驱逐（`TaintManagerEviction`）→ 重启 kubelet，节点恢复 Ready；伪造的 GPU 容量仍然保留 |

**说明**
- 排查顺序很重要：`get pod`（现象）→ `describe pod`（事件、上次退出状态）→ `logs --previous`（程序日志）→ `describe node`（节点状态和污点）。
- 第一次对 CrashLoop 采样时，正好处于循环中的 `Error` 阶段，`logs --previous` 也因容器在重启而失败；重新运行并在退避等待期间采样，拿到了日志。退避时间按指数增长（10 秒、20 秒……最长 5 分钟）。
- unreachable / not-ready 的默认 `tolerationSeconds` 是 **300 秒**：GPU 节点挂掉后，上面的 Pod 会继续显示 "Running" 约 5 分钟再加上宽限期。对训练任务来说，这意味着任务已经卡住；应通过节点状态和任务心跳或训练步数指标来发现，而不是看 Pod 状态。
- 停掉 kubelet ≠ 节点宕机：worker3 上的容器仍在运行，控制平面却认为它不可达。在真实集群中，这种"脑裂"正是有状态任务和 GPU 任务需要隔离（fencing）和谨慎驱逐的原因。
