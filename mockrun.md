# mockrun.md — 无真卡模拟 GPU 跑通 nv72 全业务流程

> 配套文档：`flow.md`（37 步业务主链，模式 B = GPUCluster/DRA 主线）｜ 可执行工程：`simtest/`
> 所有「实测」标注均来自 2026-12-25 本机真实运行记录，非纸面推演。

---

## 1. 目标与总边界

| 维度 | 结论 |
|---|---|
| 能测 | 控制面全链：CRD 对象翻译（DGD→PCS→PodGang→PodGroup）、gang 调度、HyperNode 拓扑打分、binpack 放置、DRA 对象流转、状态机（SchedulingGated→Running）、弹性闭环对象流 |
| 不能测 | NCCL/MNNVL 真实集合通信、IMEX 真实通道、CUDA 上下文、真实吞吐指标（planner 只能喂合成数据） |
| 原则 | **被测的是"决策"，不是"计算"**——所有控制器（volcano/grove）都是真实二进制读写真实 apiserver，只有"节点和容器"是假的 |

## 2. 模拟机制

### 2.1 KWOK：假节点如何以假乱真

KWOK（Kubernetes WithOut Kubelet，CNCF）不启动任何 kubelet/容器：

```text
1. 伪节点 = 一个普通 Node API 对象（无 spec.providerID、无真实心跳进程）
2. kwok-controller 按 annotation 过滤（kwok.x-k8s.io/node=fake）接管这些对象
3. Stage 引擎（ClusterStage CR）定义状态机：
   node-initialize      无 Ready 条件 → 写 conditions/addresses/allocatable，phase=Running
   node-heartbeat-with-lease  kube-node-lease/<node> 周期续租 → kubelet 缺位也不被 KCM 判死亡
   pod-ready            Pod 绑到假节点 → 跳过镜像拉取/容器创建，直接写 status.phase=Running
4. 效果：调度器看到的假节点与真节点完全无差别（Ready、有容量、可绑 Pod）
```

**关键约束（实测）**：KWOK 必须先装（`kwok.yaml` + `stage-fast.yaml` 两个 manifest）再建节点——
stage 缺失或后装时，存量节点不会被补初始化（实测踩坑 #1）。

### 2.2 组件替代矩阵

| 真实组件 | 模拟方式 | 为什么 |
|---|---|---|
| NVIDIADriver Driver DaemonSet | **跳过**（假节点直接算"驱动就绪"） | 驱动装内核模块，无卡装不了 |
| gpu-operator controller | **跳过**（手工扮演其产物） | 同上；其产物=节点 label + GPUCluster 渲染物 |
| dra-driver（compute-domain-controller + kubelet-plugins） | **伪造 ResourceSlice**（可选档）/ kind demo 模式 | controller 只读写 API 对象可真跑；kubelet-plugin 的 IMEX 段需真驱动 |
| device-plugin / gfd / validator | **不需要** | 模式 B（DRA）下资源上报走 ResourceSlice，无 device-plugin |
| container-toolkit / CDI 配置 | **真配置**（kind containerd `enable_cdi=true`） | 纯配置文件，无硬件依赖 |
| topograph | **手写 HyperNode + 节点 label**（替代 test provider 回放） | topograph 的产物就是 label/CR，直接扮演产物最简 |
| volcano 四组件 | **真实运行** | 被测核心，无硬件依赖 |
| grove operator | **真实运行**（源码构建镜像） | 同上 |
| dynamo-operator | **未装**，用 PCS 样例直接替代第 12 步 | DGD→PCS 翻译已被 grove 链路解耦 |
| dynamo worker（trtllm/vllm/sglang） | **nginx + KWOK 伪装 Running** | 不真跑推理，只验证调度/绑定 |
| planner | **跳过**（如需弹性闭环可接 dynamo `mocker` 组件喂合成指标） | 真实指标依赖真 GPU |

### 2.3 为什么调度决策链是真的

```text
真实发生的事：
  grove operator（真 Pod）watch PCS → 生成 PodGang → 转成 Volcano PodGroup(minMember)
  volcano webhook-manager（真 Pod）准入校验 PodGroup
  volcano controller-manager（真 Pod）Queue 校验 + Pending→Inqueue
  vc-scheduler（真 Pod）session 循环：gang 插件 → network-topology-aware 打分 → bind
  kube-apiserver 真实记录一切 → kubectl/日志可完整审计

伪造的只有：
  节点状态（KWOK 写）与 Pod 运行态（KWOK 写）
```

因此 gang「全有或全无」、HyperNode 打分、binpack 都是**被真实执行**的逻辑，
验证结果可信度等同于集成测试，只差"真硬件上的最终一跳"。

### 2.4 污点隔离：防止假节点吃掉真组件（最容易翻车的机制）

假节点 Ready 后容量巨大（几百 CPU），volcano/grove/kwok 的 Deployment 会被**默认 kube-scheduler**
放到假节点上 → KWOK 把它们伪装成 Running → 实际没跑（无日志、webhook EOF，实测踩坑 #2）。

解法：假节点打 `nv72.io/fake=true:NoSchedule` 污点（`20-fake-gpu-nodes.sh` 已含），
被测工作负载的 PCS podSpec 显式 toleration（`manifests/pcs-*.yaml` 已含）。

## 3. 环境前置（本机实测版本）

| 工具 | 版本 | 用途 |
|---|---|---|
| docker | 28.4（daemon 运行中） | kind 底座 + 镜像构建 |
| kind | v0.33.0 | 集群（默认拉 K8s v1.37.0 节点镜像） |
| kubectl | v1.34.1 | 客户端 |
| helm | v3.17.3 | chart 安装 |
| go | 1.25 | grove operator 源码构建 |

**网络注意（本机实测）**：`github.com`/`raw.githubusercontent.com`/docker hub/ghcr 镜像均可达；
`sigs.k8s.io` helm 仓库 301 断链（KWOK 改用 GH release manifest）；
`oci://ghcr.io/ai-dynamo/grove/grove-charts` 各版本均 404（grove 改源码构建）。

## 4. 执行步骤（正确顺序：10 → 20 → 40 → 30 → 50 → 70 → 80）

> 注意：`30-topology` 必须在 `40-volcano` 之后——HyperNode CRD（`topology.volcano.sh/v1alpha1`）由 volcano chart 提供（实测踩坑 #7）。

### Step 1 `10-cluster.sh`：kind 集群（flow.md 阶段 0）

```bash
./10-cluster.sh
```

机制：kind 四节点（1 control-plane + 2 worker 承载所有真实控制面组件）；
开启 `DynamicResourceAllocation` feature gate + `resource.k8s.io/v1beta1` runtime-config（DRA API）；
containerd 打 `enable_cdi=true`（flow.md 第 4 步的模式 B 预置——CDI 注入链的运行时前提）。
实测节点镜像为 v1.37.0（kind 0.33 默认），DRA API 走 v1。

验证：`kubectl get nodes` → 3 个 Real 节点 Ready。

### Step 2 `20-fake-gpu-nodes.sh`：KWOK + 4 假 GPU 节点（阶段 A 第 4/5 步）

```bash
./20-fake-gpu-nodes.sh
```

机制（顺序即机制，实测踩坑 #1/#2/#3）：

```text
a. kubectl apply kwok.yaml + stage-fast.yaml     ← 控制器与状态机先行
b. rollout status 等控制器就绪
c. apply 4 个 Node 对象（nv-a1/nv-a2=rack-0，nv-b1/nv-b2=rack-1）
   标注 kwok annotation + nvidia.com/gpu.present + fabric.topograph.run/rack label
   （label 是 topograph k8s engine 的产物扮演，flow.md 第 9 步输入）
d. Ready 后补两件 KWOK 不会替你做的事：
   - 打污点 nv72.io/fake=true:NoSchedule（隔离真假，见 §2.4）
   - patch capacity/allocatable（KWOK 初始化模板会把容量重置成默认 1k CPU！）
```

验证：`kubectl get nodes -L fabric.topograph.run/rack` → 4 个假节点 Ready + rack 分组；
`kubectl get leases -n kube-node-lease` → 每个假节点一条 KWOK 续租的 Lease。

### Step 3 `40-volcano.sh`：volcano 四组件（阶段 C 第 19-25 步的被测核心）

```bash
./40-volcano.sh
```

机制：本地 chart（`volcano/installer/helm/chart/volcano`，tag v1.16.1）安装
scheduler / controller-manager（内嵌 hypernode-controller）/ webhook-manager；
两处关键定制（`values-volcano.yaml`）：

```yaml
custom:
  scheduler_feature_gates: "DynamicResourceAllocation=true"   # 第 24 步：DRA 由 vc-scheduler 自处理
  scheduler_config_override: |                                 # 第 23 步：拓扑感知插件
    actions: "enqueue, allocate, backfill"
    tiers:
    - plugins: [priority, gang, conformance]
    - plugins: [drf, predicates, proportion, nodeorder, binpack,
                network-topology-aware(weight=10, binpack.cpu=5, normal-pod.enable=true)]
```

验证：`kubectl -n volcano-system get pods -o wide` → 3 个组件全部在**真节点**上 Running
（若在 nv-* 上说明污点失效，立即排查）。

### Step 4 `30-topology.sh`：HyperNode 拓扑树（阶段 A 第 9 步）

```bash
./30-topology.sh
```

机制：手写三层树扮演 topograph→hypernode-controller 的产物——
`nv72-cluster(tier2) → rack-0/rack-1(tier1) → Node 成员按 fabric.topograph.run/rack label 圈定`
（labelMatch selector，与 flow.md 第 9 步的 ClusterTopologyBinding 同构）。

验证：`kubectl get hypernodes` → 3 条；`nv72-cluster` NODECOUNT=2。

### Step 5 `50-grove.sh`：grove operator（阶段 B 第 13-15 步）

```bash
./50-grove.sh
```

机制（OCI chart 已 404，源码构建——实测踩坑 #4/#5/#6）：

```text
a. make docker-build          构建三镜像（operator/install-crds/initc，首次 3-5 分钟）
b. kind load docker-image ... 载入集群
c. 手工安装 CRD：podcliques/podcliquesets.grove.io 的 schema 超 262KB，
   kubectl apply 会把整个 manifest 写进 last-applied-configuration 注解而爆掉
   → 必须剥注解后 kubectl create（脚本已处理，已存在则跳过）
d. helm 安装本地 chart + values-grove.yaml：
   config.scheduler.profiles 必须显式加 volcano 后端，
   否则 PCS admission 直接拒绝 schedulerName=volcano（实测踩坑 #6）
```

验证：`kubectl -n grove-system get pods` → operator 1/1 Running 且在**真节点**。

### Step 6 `70-workload.sh`：提交工作负载（阶段 B 第 12 步 + 阶段 C 全程）

```bash
./70-workload.sh
```

机制：两个 PCS，一组正向一组反向：

| PCS | 结构 | 预期 |
|---|---|---|
| `nv72-sim` | prefill-leader(1) + prefill-worker(2, minAvailable=2, startsAfter=leader) + router(1)，经 PCSG `prefill` 绑定缩放，全部 `schedulerName: volcano` | PodGroup minMember=4 → gang 整体调度 |
| `nv72-blocked` | router(0.5CPU，本可调度) + big-worker(2×35CPU>节点31CPU，不可能满足) | gang 把可调度的 router 一起扣住 |

所有 podSpec 带 `nv72.io/fake` toleration（§2.4）。
Pod 先后经历：grove 创建并 **SchedulingGated**（等 PodGang 就绪）→ 解锁 → volcano 绑定。

### Step 7 `80-verify.sh`：验证清单（对应 flow.md 各阶段）

```bash
./80-verify.sh
```

### Step 8 `90-teardown.sh`：清理

## 5. 验证矩阵（实测对照）

| # | 验证点 | 命令/证据 | 实测结果 |
|---|---|---|---|
| V1 | PCS→PodGang→PodGroup 翻译 | `kubectl get podgroup -o custom-columns=...MINMEMBER` | nv72-sim=4、nv72-blocked=3 ✅ |
| V2 | gang 全体调度 | `kubectl get pods` | nv72-sim 4 Pod 同批 Running ✅ |
| V3 | gang 反例（全有或全无） | blocked 的 router 应无 nodeName | 3 Pod 全 Pending，PodGroup 卡 Inqueue ✅ |
| V4 | HyperNode 打分真实生效 | scheduler 日志 | `Allocate subJob to hyperNode success, score=0.78/1.77/44.32` ✅ |
| V5 | binpack 集中放置 | Pod 分布 | 4 Pod 全部落在 nv-a2 单节点 ✅ |
| V6 | Pod 生命周期状态机 | SchedulingGated→Running | ✅ |
| V7 | KWOK 心跳存活 | `kubectl get leases -n kube-node-lease` | 每假节点 1 条 ✅ |
| V8 | webhook 链路 | PodGroup 创建被 admission 校验 | 首次 EOF（证书未就绪）重试即过 ⚠️ |

## 6. 踩坑与解法（必读，均已固化进脚本）

| # | 现象 | 根因 | 解法 |
|---|---|---|---|
| 1 | 假节点永不 Ready | KWOK 后装/缺 stage-fast | 先 `kwok.yaml+stage-fast.yaml` 再建节点 |
| 2 | volcano/grove 无日志、webhook EOF | 组件被默认调度器放到假节点被 KWOK 伪装 Running | 假节点打 NoSchedule 污点 + 工作负载 toleration |
| 3 | gang 判定全放行（35CPU 也绑上） | KWOK 初始化模板重置容量为 1k CPU | Ready 后重新 patch allocatable |
| 4 | grove OCI chart 各版本 404 | 上游未发布/路径失效 | 源码 `make docker-build` + kind load + 本地 chart |
| 5 | grove CRD create 报 metadata.annotations 超限 | schema >262KB，apply 写 last-applied 注解爆炸 | 剥注解 + `kubectl create`（不可 apply） |
| 6 | PCS 被拒：schedulerName volcano not enabled | OperatorConfiguration 未启用后端 | values-grove.yaml 加 `config.scheduler.profiles: [default-scheduler, volcano]` |
| 7 | HyperNode apply 报 no matches | CRD 组名是 `topology.volcano.sh` 非 scheduling | 修正 apiVersion；且需在 volcano 之后执行 |
| 8 | PodGroup/webhook 偶发 EOF | admission init 证书未就绪 | 等 10s 重试 |

## 7. 可选进阶：DRA 严格档（未实测，草案）

当前实测链路的 gang 调度走 CPU 资源；要严格对齐模式 B 第 24 步（volcano 消费 ResourceClaim）：

1. 伪造每节点 `DeviceClass`（CEL: `device.driver == "fake.gpu.example.com"`）+ `ResourceSlice`
   （resource.k8s.io/v1，K8s 1.34+ 已 GA；每节点 4 个假 device）
2. PCS podSpec 加 `resourceClaims`，claim 指向该 DeviceClass
3. 观察 vc-scheduler 日志出现 DRA 分配记录
4. 边界：kubelet `NodePrepareResources` 无真实驱动应答，Pod 会停在 ContainerCreating——
   这一步本身也是有效的验证信号（分配已发生、装配需真驱动）

## 8. 上真机前的差异清单

| 模拟环境 | 真机需补 |
|---|---|
| 手工扮演的节点 label/ResourceSlice | gpu-operator 模式 B 全家桶（NVIDIADriver Driver DaemonSet + GPUCluster→dra-driver） |
| KWOK 伪装 Running | 真实容器启动 + CDI 设备注入（containerd + toolkit） |
| 手写 HyperNode | topograph 三组件 + hypernode 自动发现 |
| 无 ComputeDomain 实操 | grove auto-MNNVL → ComputeDomain → IMEX 通道建立（NCCL） |
| 无 planner 真实指标 | dcgm-exporter → planner SLA 闭环 |
