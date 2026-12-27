# NVIDIA 多机推理栈：端到端业务链（逻辑树版）

## 0. 使用说明

- 场景：GB200 NVL72 多机 PD 分离推理。
- 主线模式：B（GPUCluster/DRA）。模式 A 仅作回退。
- 调度后端：Volcano。拓扑源：topograph k8s engine。
- **树形编号**：A1–A10 / B1–B8 / C1–C7 / D1–D6 / E1–E4 / F1–F2。共 37 个动作节点。
- **STE 写法**：每句一个动作。证据单独成行。专题集中到 §9。
- **节点属性**：必要性（缺了会断哪）/ 机制（怎么做）/ 动作（做什么）/ 证据（源码坐标）。
- 交叉引用用节点号（如「见 A9」「回到 B2」）。

### 0.1 版本锚定（2026-12-25）

| 仓库 | 版本 | HEAD |
|---|---|---|
| volcano | v1.16.1 | a254367 |
| dynamo | v1.8.0 | 96860cc |
| topograph | v1.3.0 | 1c397d0 |
| k8s-dra-driver-gpu | v25.12.0 | 0882da8 |
| gpu-operator | v26.7.3 | dd9e434 |
| grove | v0.2.2-beta1 | 37a420f |

### 0.2 仓库 → 组件速查

| 仓库 | 组件 |
|---|---|
| gpu-operator | controller + NVIDIADriver CR + GPUCluster CR（模式 B）；ClusterPolicy operands（模式 A 回退） |
| k8s-dra-driver-gpu | compute-domain-controller、两个 kubelet-plugin、compute-domain-daemon、gpu-kubelet-plugin、webhook |
| topograph | API server、node-observer、node-data-broker |
| volcano | vc-scheduler、controller-manager、webhook-manager、hypernode-controller-manager |
| grove | PCS/PCLQ/PCSG/PodGang controllers、clustertopology、调度后端×5、auto-MNNVL、PodGang API |
| dynamo | dynamo-operator、frontend、router、planner、kv_state_agent、engine workers、inference-gateway |

### 0.3 术语表（统一词汇）

| 术语 | 定义 |
|---|---|
| PCS | PodCliqueSet。一份 YAML 定义整个推理服务：角色、顺序、副本数 |
| PCLQ | PodClique。同一角色的 Pod 编组。如 prefill-worker×4 |
| PCSG | PodCliqueScalingGroup。必须同进退的角色捆绑。如 leader+worker 成套伸缩 |
| PodGang | 调度原子合同。这批 Pod 全部到位或一个不起 |
| ComputeDomain（CD） | 一组需要 NVLink 互联的 Pod 的通信域。粒度 = 副本 × 组 |
| DGD | DynamoGraphDeployment。dynamo 的服务定义对象 |
| CDI | Container Device Interface。设备注入容器的标准 |
| IMEX | 跨节点 NVLink 的 IPC 通道机制。由 CD 驱动编排 |
| HyperNode | volcano 的层级网络拓扑 CRD |
| DRA | Kubernetes Dynamic Resource Allocation。设备动态分配框架 |

---

## 1. 逻辑树总览

```text
nv72 业务链（37 节点）
├─ A 初始化（10）
│   ├─ A1 helm 安装（CRD×2 + CR×2 + operator）
│   │   ├─ A1.1 路径 B1：operator 管驱动（NVIDIADriver CR）
│   │   └─ A1.2 路径 B2：宿主机预装
│   ├─ A2 controller 按 CR 分派 state manager（驱动 + 组件）
│   ├─ A3 发布 ResourceSlice
│   ├─ A4 宿主机预置 toolkit/CDI
│   ├─ A5 渲染 DCGM/exporter
│   ├─ A6 模式 A 参考（ClusterPolicy，互斥）
│   ├─ A7 broker 采集 clique ID
│   ├─ A8 observer 触发拓扑生成
│   ├─ A9 engine 写 label → HyperNode + ClusterTopology
│   └─ A10 dynamo-operator 安装 DGD CRD
├─ B 部署（8）
│   ├─ B1 用户提交 DGD
│   ├─ B2 翻译为 PodCliqueSet
│   ├─ B3 展开 PCLQ/PCSG
│   ├─ B4 dra-driver webhook 校验 claim
│   ├─ B5 聚合 PodGang
│   ├─ B6 创建 ComputeDomain（引用 §9.4）
│   ├─ B7 写 Volcano PodGroup
│   └─ B8 CD controller watch
├─ C 调度（7）
│   ├─ C1 webhook 校验 PodGroup
│   ├─ C2 controller-manager 推进 Inqueue
│   ├─ C3 vc-scheduler 开 session + Queue 排序
│   ├─ C4 gang 插件校验凑齐
│   ├─ C5 拓扑打分 + 细排
│   ├─ C6 DRA 校验（volcano 自处理）
│   └─ C7 bind
├─ D 装配（6）
│   ├─ D1 NodePrepareResources
│   ├─ D2 生成 CDI spec
│   ├─ D3 IMEX daemon/channel + 第二条 CDI 条目
│   ├─ D4 CDI 名单 → CRI
│   ├─ D5 containerd 挂载 + 启动容器
│   └─ D6 worker NCCL/MNNVL
├─ E 运行（4）
│   ├─ E1 inference-gateway 入口
│   ├─ E2 frontend → router
│   ├─ E3 kv_state_agent 上报 → KV-aware 路由
│   └─ E4 dcgm-exporter 指标
└─ F 闭环（2）
    ├─ F1 planner 决策写回 DGD
    └─ F2 回到 B2 重新部署
```

---

## 2. 阶段 A：集群初始化

### A1 helm 安装引导

- 必要性：集群先有 CRD 才能接收 CR。先有 operator 才能对账。本节点是后续一切对象的存在前提。
- 机制：helm 读 values → 渲染 crds/ 与 templates/ → 先装 CRD 再建 CR → 部署 operator 本体。

- 动作：管理员执行一条 helm 命令。

```bash
helm upgrade --install gpu-operator nvidia/gpu-operator \
  --set clusterPolicy.deployCR=false \
  --set gpuCluster.deployCR=true \
  --set driver.nvidiaDriverCRD.enabled=true
```

- 动作：chart 安装 `NVIDIADriver` CRD 与 `GPUCluster` CRD。
- 事实：`ClusterPolicy` CRD 同时安装。模式开关只控制 CR 实例渲染。CRD 永远全装。
- 动作：chart 渲染 `NVIDIADriver/default` CR。参数取自 `values.driver.*`。
- 动作：chart 渲染 `GPUCluster` CR。参数取自 `values.draDriver/dcgm/dcgmExporter/hostPaths`。
- 事实：GPUCluster CR 带 `helm.sh/resource-policy: keep`。keep 只防删除。upgrade 仍按 values 覆盖。
- 动作：chart 部署 gpu-operator Deployment。镜像内嵌五套 state 模板。
- 证据：`templates/nvidiadriver.yaml`；`templates/gpucluster.yaml`。

#### A1.1 路径 B1：operator 管驱动（主路径）

- 必要性：驱动要写宿主内核。需特权安装容器。人工登节点装驱动不可扩展。operator 统一管版本/升级/驱逐。
- 机制：CR 触发 Driver state → Driver DaemonSet → 特权容器 chroot 宿主机安装。详见 §9.6。
- 动作：管理员设置 `driver.nvidiaDriverCRD.enabled=true`。
- 动作：chart 创建 `NVIDIADriver/default` CR。
- 门禁：`validations.yaml:5`。GPUCluster + `driver.enabled=true` 且未开该 CRD → 安装直接失败。

#### A1.2 路径 B2：宿主机预装

- 必要性：部分安全基线禁止特权安装器。Golden 镜像流程已含驱动。需免安装器路径。
- 机制：OS 镜像构建期嵌入驱动。GPUCluster 的 hostPaths 告知容器驱动库位置。validator 只校验不安装。
- 动作：管理员设置 `driver.enabled=false`。
- 前提：宿主机镜像预装驱动。
- 对接：`hostPaths.driverInstallDir=/run/nvidia/driver`。

### A2 controller 按 CR 分派 state manager

- 必要性：CR 只是声明。声明不会自动变成 DaemonSet/DeviceClass。不同 CR 生命周期不同，需独立对账状态机。
- 机制：watch CR 变更 → manager 按 kind 分派 state → state 渲染镜像内嵌模板 → 直接 apply。全程无 helm。
- 动作：gpu-operator controller 启动。watch 两个 CR。
- 机制：controller 按 CR kind 分派 state manager。见 `manager.go:113-119`。运行期不调 helm。
- 动作：`NVIDIADriver/default` 触发 Driver state。
- 动作：Driver state 拉起 Driver DaemonSet。
- 效果：节点完成驱动安装。内核模块加载。`/dev/nvidia*` 暴露。安装原理见 §9.6。
- 动作：`GPUCluster` 触发四个 state。渲染 dra-driver 全家桶。
- 产物：compute-domain-controller（Deployment）。gpu/compute-domain 两个 kubelet-plugin（DaemonSet）。
- 证据：`manager.go:126-144`；golden `gpucluster-dra-driver-full-spec.yaml`。
- 深度定制：才手写 GPUCluster CR。模板 `config/samples/nvidia_v1alpha1_gpucluster.yaml`。

### A3 发布 ResourceSlice

- 必要性：DRA 协议里调度器只消费 ResourceSlice/ResourceClaim。没有它 C6 无法校验 GPU 供给。
- 机制：controller 探测节点设备 → 构造 ResourceSlice（driver + 设备属性 + 节点绑定）→ 发布到 apiserver。
- 动作：compute-domain-controller 扫描节点设备。
- 动作：controller 发布 ResourceSlice 到 kube-apiserver。
- 事实：ResourceSlice 是模式 B 的资源上报通道。取代模式 A 的 device-plugin gRPC。
- 事实：GPUCluster spec 仅 `daemonsets/dcgm/dcgmExporter/draDriver/hostPaths` 五字段。不部署 device-plugin/gfd/validator。

### A4 宿主机预置 toolkit/CDI

- 必要性：CDI spec 只是清单。真正挂设备的是 runtime。runtime 不开 CDI 则 D5 挂载失败。
- 机制：OS 镜像内置 nvidia-container-toolkit。containerd 配置 `enable_cdi=true`。CDI 目录约定 `/etc/cdi` 与 `/var/run/cdi`。
- 前提：宿主机镜像预置 container-toolkit。
- 前提：containerd 启用 `enable_cdi=true`。
- 效果：运行时具备设备注入能力。阶段 D 的 CDI 注入依赖此预置。

### A5 渲染 DCGM

- 必要性：planner 的扩缩决策（F1）依赖真实 GPU 指标。观测依赖利用率/功耗/健康数据。无指标则闭环断裂。
- 机制：GPUCluster 字段 → state-dcgm / state-dcgm-exporter → 渲染 DaemonSet → exporter 抓 hostengine → 暴露 Prometheus 指标。
- 动作：GPUCluster 渲染 DCGM hostengine 与 dcgm-exporter。
- 效果：节点输出 GPU 指标。供观测与 planner 决策。

### A6 模式 A 参考（ClusterPolicy）

- 必要性：K8s <1.32 的旧集群无 DRA 能力。需要兼容路径保证产品可用面。
- 机制：ClusterPolicy → 渲染 driver/toolkit/device-plugin/gfd/validator operands → device-plugin gRPC 上报资源 → kube-scheduler 走 extended resource 调度。与模式 B 互斥由 values 校验保证。
- 事实：模式 A 走 device-plugin 栈。与 GPUCluster 互斥。
- 动作：operator 拉 driver/toolkit/device-plugin/validator/gfd operands。
- 上报：资源经 device-plugin gRPC 上报 kubelet。
- 定位：仅作不支持 DRA 的旧集群回退。对照表见 §9.5。

### A7 broker 采集 clique ID

- 必要性：拓扑放置（C5）需要「谁与谁物理同域」的事实。clique ID 只存在于节点本地（nvidia-smi）。必须有人搬进 apiserver。
- 机制：broker 在节点本地执行 nvidia-smi 查询 → 汇成 annotation 写回本节点 Node 对象 → 全集群可读。
- 动作：node-data-broker（DaemonSet）执行 `nvidia-smi --query-gpu=fabric.clusterUuid,fabric.cliqueId`。
- 动作：broker 写节点 annotation。如 `accelerator.topograph.run/domain: nvl2`。
- 证据：`pkg/accelerator/nvidia_smi.go:26`；`cmd/node-data-broker/main.go:221`。
- 消歧：两个 clique 的职责区分见 §9.7。

### A8 observer 触发拓扑生成

- 必要性：节点集动态变化（扩容/故障替换）。拓扑是动态事实。需变更触发，避免轮询风暴。
- 机制：watch Node/Pod 事件 → requestAggregationDelay 窗口合并 → 一次 generate 调用 → provider 管线合成。
- 动作：node-observer 聚合节点与 Pod 变更。
- 动作：node-observer 触发 `POST /v1/generate`。
- 动作：API server 调用 provider 合成规范化拓扑。provider 含 dra provider（读 ResourceSlice）。

### A9 engine 写拓扑 label

- 必要性：各调度消费者读取格式不同（volcano 吃 HyperNode CR，grove 吃 ClusterTopologyBinding）。需把规范化拓扑翻译成各自格式。
- 机制：k8s engine 把拓扑映射为节点 label。hypernode-controller-manager 同步维护 HyperNode 树。grove 通过 Binding 建立业务域到 key 的映射。
- 动作：k8s engine 写 `fabric.topograph.run` 节点 label。
- 动作：volcano hypernode-controller-manager 据此维护 HyperNode 树。
- 动作：grove clustertopology controller 通过 ClusterTopologyBinding 映射拓扑域到 label key。

### A10 安装 DGD CRD

- 必要性：dynamo 的服务定义（组件/副本/互联组）需要声明式承载对象。无 CRD 则用户无法提交推理服务。
- 机制：crd-apply 子命令 apply CRD → 用户随后提交 DGD 实例 → B 阶段接管翻译。
- 动作：dynamo-operator 的 crd-apply 子命令安装 DGD CRD。

---

## 3. 阶段 B：部署期

### B1 用户提交

- 动作：用户提交 DynamoGraphDeployment。
- 动作：dynamo-operator 的 DGD controller watch 到变更。

### B2 翻译为 PodCliqueSet

- 动作：dgd_grove_workloads_reconciler 渲染 PodCliqueSet。
- 事实：每个角色一个 PCLQ。leader 与 worker 分列。
- 事实：PCSG 绑定 prefill 与 decode 两个班子。router 独立。
- 附带：注入 `grove.io/mnnvl-group` 注解与拓扑约束。

### B3 展开 PCLQ/PCSG

- 动作：grove PCS controller 展开 replica 与启动顺序（`startsAfter`）。
- 动作：controller 生成 PodClique 与 PCSG 对象。

### B4 校验 claim

- 动作：PCS 渲染的 Pod 携带 ResourceClaim/ResourceClaimTemplate。
- 动作：dra-driver webhook 校验 DeviceClaim 的 nvidia 参数。
- 证据：`/validate-resource-claim-parameters`。

### B5 聚合 PodGang

- 动作：grove PodGang controller 把每个副本聚合为 PodGang。
- 语义：`minAvailable` 全有或全无。

### B6 创建 ComputeDomain

- 前提：operator 配置 `autoMNNVLEnabled=true`。默认 false。见 `operator/charts/values.yaml:136`。
- 动作：grove 读取 mnnvl-group 注解。
- 动作：grove preflight 校验 ComputeDomain CRD。
- 动作：grove 按「分组逻辑 × replica」创建 ComputeDomain。写入 kube-apiserver。
- 分组逻辑：见 §9.4。粒度/KV 路径/扩缩：见 §9.4。
- 事实：传统路径由人手写 CD 并手动接 resourceClaims。auto-MNNVL 自动化这两步。

### B7 写 Volcano PodGroup

- 动作：grove volcano backend 写 PodGroup。
- 映射：`MinMember = PodGang.minAvailable`。`SubGroupPolicy = 各角色 subGroupSize`。
- 动作：backend 给 Pod 打 `schedulerName: volcano`。
- 证据：`grove/operator/internal/scheduler/volcano/backend.go:122-123`。

### B8 CD controller watch

- 动作：compute-domain-controller watch 新 ComputeDomain。
- 动作：controller 准备成员名单与通道预算。

---

## 4. 阶段 C：调度期

### C1 webhook 校验 PodGroup

- 动作：volcano webhook-manager 校验 PodGroup。填充默认值。
- 动作：校验通过后写入 kube-apiserver。

### C2 推进 Inqueue

- 动作：controller-manager 的 podgroup 控制器确认所属 Queue 存在。
- 动作：podgroup 状态从 Pending 推进为 Inqueue。
- 动作：queue 控制器同步 Queue 聚合状态。

### C3 session 与 Queue 排序

- 动作：vc-scheduler 开 session。抓取 Inqueue 的 PodGroup。
- 动作：Queue 排序。proportion/drf 插件定份额。

### C4 gang 校验

- 动作：gang 插件校验 MinMember 与各 subGroupSize 能否凑齐。
- 效果：凑不齐则整组挂起。这是「全有或全无」的调度器内部落点。

### C5 拓扑打分

- 前提：predicates 插件先过滤候选节点。
- 动作：network-topology-aware 插件按 HyperNode 树打分。
- 权重：`hypernode.binpack.cpu/memory`。偏好同 HyperNode 或最近公共祖先装箱。
- 数据源：HyperNode 树由 hypernode-controller-manager 持续维护。见 A9。
- 动作：nodeorder 插件细排。

### C6 DRA 校验

- 前提：vc-scheduler 开启 `DynamicResourceAllocation=true`。
- 动作：vc-scheduler 自读 ResourceSlice。校验候选节点满足 ResourceClaim。
- 事实：Pod 的 schedulerName 是 volcano。kube-scheduler 不经手。DRA 判断由 volcano 完成。

### C7 bind

- 动作：gang 全体通过后执行 bind。
- 动作：绑定结果写回 kubelet。

---

## 5. 阶段 D：节点装配期

### D1 准备资源

- 动作：kubelet 对每个 Pod 发起 gRPC `NodePrepareResources`。
- 动作：调用 gpu-kubelet-plugin。

### D2 生成 CDI spec

- 动作：gpu-kubelet-plugin 读 checkpoint 的 DeviceAllocationState。
- 动作：生成 CDI spec。qualified name 如 `nvidia.com/gpu=<uuid>`。
- 动作：写入 CDI registry。返回 PreparedDevices 给 kubelet。

### D3 IMEX 通道

- 动作：compute-domain-kubelet-plugin 按 clique 拉起 IMEX daemon。
- 形态：per-CD 或同节点共享。
- 动作：daemon 分配 IMEX channel。
- 动作：插件追加第二条 CDI 条目到同一 registry。
- 副作用：daemon 写节点 label `resource.nvidia.com/computeDomain{,.cliqueID}`。见 §9.7。

### D4 注入清单

- 动作：kubelet 把 CDI 设备名清单填入容器 spec。
- 动作：经 CRI 交给 containerd。

### D5 启动容器

- 动作：containerd 解析 CDI registry。走 nvidia-container-toolkit hook。
- 动作：挂载 `/dev/nvidia*` 与 IMEX channel。
- 动作：kubelet 启动容器。

### D6 集合通信

- 动作：dynamo worker（trtllm/vllm/sglang）初始化 NCCL。
- 效果：跨节点集合通信走 MNNVL fabric。

---

## 6. 阶段 E：运行期

### E1 流量入口

- 动作：客户端请求经 inference-gateway（Gateway API 网关）转发。

### E2 前端路由

- 动作：dynamo frontend 监听请求。转交 router。

### E3 KV-aware 路由

- 动作：kv_state_agent 从各 worker 采集 KV cache 状态。上报 router。
- 动作：router 按 KV 状态分发（prefill → decode）。

### E4 指标输出

- 动作：dcgm-exporter 持续输出 GPU 指标。
- 动作：deploy/observability 栈（Prometheus/Grafana）聚合。供观测与 planner。

---

## 7. 阶段 F：弹性闭环

### F1 planner 决策

- 动作：planner 分析吞吐与 SLA 指标。
- 动作：planner 写回 DGD 副本数。

### F2 重新部署

- 动作：dynamo-operator 感知 DGD 变更。
- 动作：回到 B2。grove 重新生成工作负载。重复 C/D 链。

---

## 8. 全链数据流图

```mermaid
flowchart LR
    subgraph A[初始化]
        GO[gpu-operator] --> DRV[NVIDIADriver→DriverDaemonSet<br/>GPUCluster→dra-driver]
        GO --> DRAD[dra-driver]
        NDB[broker] --> NO[observer] --> TAS[topograph API] --> ENG[k8s engine] --> LB[节点label] --> HN[HyperNode/ClusterTopology]
    end
    subgraph B[部署]
        U[用户] --> DGD[DGD] --> DOP[dynamo-operator] --> PCS[PodCliqueSet]
        PCS --> PG[PodGang] --> CD[ComputeDomain] & VPG[Volcano PodGroup]
    end
    subgraph C[调度]
        VPG --> WH[webhook-manager] --> APIS[kube-apiserver]
        APIS --> CM[controller-manager<br/>Pending→Inqueue]
        CM --> VS[vc-scheduler<br/>Queue→gang→HyperNode打分→DRA校验] --> BIND[bind] --> KL[kubelet]
        HN -.-> VS
        CD --> CDC[compute-domain-controller]
    end
    subgraph D[装配]
        KL --> NPR[NodePrepareResources] --> GKP[gpu-kubelet-plugin] & CDKP[compute-domain-kubelet-plugin]
        CDKP --> IMEX[IMEX daemon/channel]
        GKP & CDKP --> CDIS[CDI spec] --> CT[containerd] --> WK[dynamo worker+NCCL]
    end
    subgraph E[运行]
        U2[client] --> IGW[inference-gateway] --> FE[frontend] --> RT[router]
        KVA[kv_state_agent] --> RT
    end
    PL[planner] -.->|写 DGD| DGD
```

---

## 9. 机制专题（逻辑树的机制分支）

### 9.1 谁装谁（四级分工）

| 产物 | 安装者 | 动作本质 | 特权容器 |
|---|---|---|---|
| CRD + CR + operator 本体 | helm（引导一次） | apply 静态 YAML | 否 |
| 组件（dra-driver/DCGM/validator…） | gpu-operator controller | state manager 渲染内嵌模板后直接 apply | 否 |
| 驱动（内核模块 + 用户态库） | Driver DaemonSet | chroot 宿主机安装 | **是（唯一）** |
| 运行 | kubelet | 普通拉镜像 | 否 |

- 证据：golden `gpucluster-dra-driver-full-spec.yaml`。1 个 CR 渲染 3 ClusterRole+1 DaemonSet+1 Deployment+5 DeviceClass+4 Role+3 SA+1 VAP。

### 9.2 顺序门禁（先驱动后组件）

- 事实：helm 一次下发两个 CR。两个 controller 并行对账。互不读取对方状态。
- 门禁：kubelet-plugin 的 initContainer 跑 `nvidia-validator COMPONENT=driver WITH_WAIT=true`。
- 行为：驱动未就绪 → init 重试。Pod 停在 Init。就绪后自动续上。
- 探针：state-dra-validation DaemonSet 用 adminAccess ResourceClaim 索要 1 张 GPU 实跑校验。
- 汇总：结果写入 `GPUCluster status.conditions`。见 `conditions/gpucluster.go:43`。

### 9.3 升级语义

| 对象 | 触发 | 流程 | OS 重启 |
|---|---|---|---|
| 组件 | 改 GPUCluster CR 的 version 字段 | controller 重渲染 → kubelet 原生滚动更新 | 无 |
| 驱动 | 改 NVIDIADriver CR 的 spec.version | upgradePolicy 六字段编排（见下） | 无 |
| 宿主机内核 | OS 事件 | 驱动容器对新内核重装模块 | **是（OS 事件）** |

- 驱动升级流程：drain/podDeletion 清退 GPU Pod → 旧 Pod preStop 撤标记 → init 卸旧版 → 新版 insmod + 库更新 → validator 复验 → 下游放行。
- 字段：autoUpgrade/drain/maxParallelUpgrades/maxUnavailable/podDeletion/waitForCompletion。
- 约束：rmmod 前不能有进程占用 `/dev/nvidia*`。这是 drain 存在的原因。

### 9.4 MNNVL 专题

**分组逻辑**（`computedomain.go:247-300` + `mnnvl/helpers.go`）：

- 筛：只收有 GPU 申请的 clique。非 GPU 跳过。防孤儿 CD。
- 解：`grove.io/mnnvl-group` 按 PCLQ→PCSG→PCS 三层取最近存在者。值 "none" 即显式退出。
- 并：同名 group 去重成组。
- 展开：每个 expected replica × 每个 group 渲染一个 CD。

**粒度模型**：

- CD 总数 = `PCS.replicas × MNNVL 组数`。
- 命名：`{pcs-name}-{replica-index}-{group-name}`。见 `auto-mnnvl.md:85`。
- 一个完整推理栈 = 1 个 PCS。replica = 整套栈的完整拷贝。
- replica 级扩缩 = 增删整套拷贝份数。planner 决策。增删 CD。
- 组内级扩缩 = 改某副本内某角色的 Pod 数。PCSG HPA 决策。CD 无感。

**KV 路径**（CD 边界即 IMEX 通道边界）：

| 划分 | KV 路径 | 适用 |
|---|---|---|
| prefill+decode 同 group | NIXL over NVLink/IMEX 直传 | 单域 NVL72 内。带宽最优 |
| 分 group | UCX/RDMA | 池超域容量。Dynamo 官方 K8s 文档默认 |

- 证据：`overview.md:76`（默认隔离阻断 Pod 间 NVLink）；`overview.md:302`（IMEX 启用后同域可走 NVLink）。

**弹性与保护**：

- CD 弹性：`numNodes=0` + IMEX daemon 不等 peer。组内扩缩无感。见 `computedomain.go:502-505`。
- 生命周期：scale-out 建新 CD。scale-in 删。finalizer 防手删。

### 9.5 模式对照

决策树：集群支持 DRA？→ 否：模式 A。是：模式 B → operator 管驱动？→ 是：B1。否：B2。

| 项 | 模式 A：ClusterPolicy | 模式 B：GPUCluster |
|---|---|---|
| 底层机制 | Device Plugin 框架 | DRA 框架 |
| 驱动 | driver operand | B1：NVIDIADriver CR / B2：宿主机预装 |
| toolkit/device-plugin/gfd/validator | 全部 operand 化 | 宿主机预置或不部署 |
| DRA driver | 不含（另装 chart） | draDriver 字段托管 |
| 共存 | 两个 CR 同时部署 = 非法 | 同左 |

### 9.6 驱动安装原理

- 容器结构（`manifests/state-driver/0500_daemonset.yaml`）：
  - initContainer `k8s-driver-manager`：版本判定。旧版清理（`uninstall_driver`）。升级驱逐 GPU Pod。
  - 主容器 `nvidia-driver-ctr`：privileged。宿主 `/` 挂到 `/host`。命令 `nvidia-driver init`。
- 安装步骤：探测宿主内核 → chroot 编译内核模块 → insmod 进宿主内核 → 用户态库写宿主盘 → 建 `/dev/nvidia*` → `nvidia-smi` 自检。
- 就绪标记：`/run/nvidia/validations/.driver-ctr-ready`。preStop 撤标记。
- 注意：DRA 组件 Pod 内没有 k8s-driver-manager。它的 init 容器只做校验。校验 ≠ 安装。

### 9.7 两个 clique 消歧

| | 发现面（topograph） | 运行面（dra-driver） |
|---|---|---|
| 数据来源 | nvidia-smi 读硬件 fabric.cliqueId | 自己分配（`cdclique.go`） |
| 产物 | 节点 annotation（`accelerator.topograph.run/*`） | 节点 label（`resource.nvidia.com/computeDomain{,.cliqueID}`） |
| 目的 | 调度放置 | CD 运行期成员与通道 |
| 时序 | 常驻发现（A7） | Pod 调度后（D3） |

- 衔接：topograph DRA provider 可从节点 label 读 accelerator domain。默认 key `nvidia.com/gpu.clique`。与 dra-driver 实际写的 key 不同。集成时需配置对齐。
- 事实：dra-driver 不写 annotation。但写 label。

---

## 10. 关键内部概念速查（L2）

| 概念 | 所属 | 作用 |
|---|---|---|
| PodGroup.spec.MinMember + SubGroupPolicy | volcano 1.14 | gang 成员数 + 角色子组 |
| HyperNode CRD | volcano（topology.volcano.sh） | 层级网络拓扑树 |
| fabric.topograph.run label | topograph | 节点拓扑事实来源 |
| ComputeDomain（resource.nvidia.com） | k8s-dra-driver-gpu | MNNVL 域生命周期 |
| ResourceSlice / ResourceClaim | K8s DRA | 设备分配协议 |
| NodePrepareResources gRPC | kubelet ↔ dra-driver | 节点侧资源准备入口 |
| CDI spec | dra-driver → containerd | 设备/通道注入标准 |
| grove.io/mnnvl-group 注解 | grove | MNNVL 分组声明 |
| DynamicResourceAllocation gate | volcano | vc-scheduler 自处理 DRA 调度 |
| NVIDIADriver CR | gpu-operator | 独立驱动安装生命周期 |

---

## 11. 附录：未入主链组件清单

| 仓库 | 组件 | 原因 |
|---|---|---|
| volcano | agent / agent-scheduler | 混部/超卖/QoS 增强。主链不经手 |
| volcano | network-qos | QoS 场景专用 |
| volcano | cli | 运维 CLI |
| grove | cert controller | 证书 plumbing |
| grove | kai/kueue/kube/lpx 后端 | 可插拔备选。lpx 不能直连 volcano，仅可经 fallback 混跑。见 `lpx/backend.go:41,73,141` |
| grove | cli-plugin、install-crds | 工具 |
| dynamo | lpx controller | 替代编排模式。与 B2 的 reconciler 二选一 |
| dynamo | dgdr-run-publisher、dgd-apply-overrides | 状态/运维 |
| dynamo | global-discovery-mcs、global_router、global_planner | 多集群场景 |
| dynamo | power-agent、pre-deployment、utils、mocker 等 | 可选与研发 |
| gpu-operator | migManager、gds、gdrcopy、vgpu/vfio/kata 系、nodeStatusExporter | 按需 operands |
| gpu-operator | manage-crds、must-gather、cleanup-gpuclusters 等 | 运维工具 |
| topograph | kwok-nodes | 测试 |
| k8s-dra-driver-gpu | （无遗漏） | 5 个 cmd 全部入链。compute-domain-daemon 并入 D3 |

---

## 12. 模拟试验台

- 可执行工程：`simtest/`。手册：`mockrun.md`。
- 机制：KWOK 假节点。volcano/grove 真实运行。决策链全部真实执行。
- 实测通过项：PCS→PodGang→PodGroup 转换。gang 全体调度。gang 反例。HyperNode 打分。binpack 放置。
- 不可模拟：NCCL/MNNVL/IMEX。真实 GPU 计算。
