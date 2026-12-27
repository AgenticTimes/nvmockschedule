# NVIDIA 多机推理栈：端到端完整业务链

> 场景：GB200 NVL72 多机 PD 分离推理；**驱动/资源模式 = B（GPUCluster/DRA，主推）**；Grove 调度后端 = Volcano，拓扑源 = topograph k8s engine。
> 编号连续，每句保持「上游组件 + 动作 → 下游组件」格式。

## 0.1 版本锚定（2026-12-25 切换到最新 tag）

| 仓库 | 检出版本 | HEAD | 基准日期 |
|---|---|---|---|
| volcano | `v1.16.1` | a254367 | 2026-11-23 |
| dynamo | `v1.8.0` | 96860cc | 2026-12-17 |
| topograph | `v1.3.0` | 1c397d0 | 2026-12-10 |
| k8s-dra-driver-gpu | `v25.12.0`（YY.MM 版本制） | 0882da8 | tag 最新 |
| gpu-operator | `v26.7.3` | dd9e434 | 2026-11-17 |
| grove | `v0.2.2-beta1`（尚无 stable tag，最新为 beta） | 37a420f | 2026-12-07 |

> 注：grove 无 stable tag，dynamo-operator 依赖的 grove API 为 `v0.2.1-beta1`；flow.md 各结论已按上述 tag 复核。

## 术语一句话（CTO 版）

| 概念 | 一句话 |
|---|---|
| PCS | 一份 YAML 定义整个推理服务（角色+顺序+副本数），改它=改服务形态 |
| PCLQ | 同一角色的 Pod 编组（如"4 个 prefill worker"），最小管理单元 |
| PCSG | 必须同进退的角色捆绑（1 leader+4 worker 一个班子），只整体伸缩 |
| PodGang | 调度军令状：这批 Pod 全部到位或一个不起（gang 原子性） |
| ComputeDomain | 一组需要 NVLink 互联的 Pod 的通信域（粒度=副本×组） |

---

## 0. 仓库 → 组件速查

| 仓库（本地目录） | 关键组件 |
|---|---|
| `gpu-operator` | **模式 B 主线**：gpu-operator controller + `NVIDIADriver` CR（Driver DaemonSet）+ `GPUCluster` CR（dra-driver 全家桶 + DCGM）；模式 A（ClusterPolicy：toolkit/device-plugin/gfd 等 operands）仅作回退 |
| `k8s-dra-driver-gpu` | compute-domain-controller、compute-domain-kubelet-plugin、compute-domain-daemon、gpu-kubelet-plugin、webhook |
| `topograph` | topograph API server（provider×engine 管线）、node-observer、node-data-broker |
| `volcano` | vc-scheduler、controller-manager、webhook-manager、hypernode-controller-manager、Queue/Job controllers |
| `grove` | PCS/PCLQ/PCSG controllers、PodGang controller、clustertopology controller、scheduler backends（volcano/kai/kueue/kube/lpx）、auto-MNNVL、PodGang API |
| `dynamo` | dynamo-operator（DGD controller + dgd_grove_workloads_reconciler）、frontend、router、planner、kv_state_agent、engine workers（trtllm/vllm/sglang）、inference-gateway、power-agent |

---

## 阶段 A：集群初始化（一次性，常驻）

1. **helm 安装 gpu-operator，交付物首先就是两个 CRD**：`NVIDIADriver` + `GPUCluster`（随 chart `crds/` 注册到 apiserver；`ClusterPolicy` CRD 同样会装上——模式开关只控制 **CR 实例**是否渲染，CRD 永远全装）。**用户唯一动作是这一条命令，不手写任何 CRD/CR 文件**：
   ```bash
   helm upgrade --install gpu-operator nvidia/gpu-operator \
     --set clusterPolicy.deployCR=false \
     --set gpuCluster.deployCR=true \
     --set driver.nvidiaDriverCRD.enabled=true
   ```
   同一次 install 中 chart 还渲染：`NVIDIADriver/default` CR（`templates/nvidiadriver.yaml`，参数取自 `values.driver.*`）、`GPUCluster` CR（`templates/gpucluster.yaml`，带 `helm.sh/resource-policy: keep`）、**gpu-operator Deployment 本体**（镜像内嵌 `manifests/state-*` 五套模板）。
   - 备选 **路径 B2（宿主机预装）**：`--set driver.enabled=false`，管理员/节点初始化系统预装驱动，`hostPaths.driverInstallDir=/run/nvidia/driver` 对接；chart 校验 `validations.yaml:5`——GPUCluster + `driver.enabled=true` 却未开 NVIDIADriver CRD 时安装直接 fail，两条路径必选其一。

2. **gpu-operator controller 启动，按 CR 分派独立 state manager**（`manager.go:113-119`，运行期不调 helm）：
   - `NVIDIADriver/default` → Driver state → 拉起 **Driver DaemonSet**：在节点上安装驱动、加载内核模块，暴露 `/dev/nvidia*`（路径 B1）。
     「容器装宿主机驱动」原理（`manifests/state-driver/0500_daemonset.yaml`）：initContainer `k8s-driver-manager`（`driver-manager uninstall_driver`）做版本判定/旧版清理，升级时按 `ENABLE_GPU_POD_EVICTION` 驱逐 GPU Pod；主容器 `nvidia-driver-ctr`（privileged，宿主 `/` 挂到 `/host`）执行 `nvidia-driver init`——探测宿主内核 → chroot 编译/安装 nvidia 内核模块并 insmod 进宿主内核 → 用户态库写宿主文件系统（对接 `driverInstallDir=/run/nvidia/driver`）→ 创建 `/dev/nvidia*` → `nvidia-smi` 自检 → 写标记 `/run/nvidia/validations/.driver-ctr-ready` 后常驻保活，`preStop` 撤标记；下游校验链：validator → 该标记 → dra-driver init（WITH_WAIT）放行。
     **升级语义（组件 vs 驱动）**：①组件（dra-driver/DCGM/exporter）=改 `GPUCluster` CR 的 `version` 字段 → controller 重渲染 → kubelet 原生滚动更新，无 OS 重启；②驱动 = 改 `NVIDIADriver` CR 的 `spec.version` → driver controller 按 `upgradePolicy` 六字段（autoUpgrade/drain/maxParallelUpgrades/maxUnavailable/podDeletion/waitForCompletion，drain 与驱逐由 k8s-driver-manager 镜像执行）先逐节点清退 GPU Pod（rmmod 前不能有进程占用 `/dev/nvidia*`）→ 旧 Pod preStop 撤标记 → init 卸旧版 → 新版 insmod + 库更新 → validator 复验 → 下游自动放行——**全程无 OS 重启**（insmod/rmmod 在运行内核上完成）；仅当宿主机内核升级时才需要重启（那是 OS 事件，驱动容器随后对新内核重装模块）。
   - `GPUCluster` → 渲染 **dra-driver 全家桶**：**compute-domain-controller**（Deployment）+ gpu/compute-domain 两个 **kubelet-plugin**（DaemonSet，含只校验不安装的驱动校验 init 容器）。深度定制 GPUCluster 时才手写 CR，模板 `config/samples/nvidia_v1alpha1_gpucluster.yaml`。注意：DRA 组件是**常规组件**——Pod 内没有 `k8s-driver-manager`（它仅存在于 Driver DaemonSet），kubelet-plugin 的 init 容器只是借 `nvidia-validator` 校验驱动就绪，校验≠安装。
   - **顺序控制**：helm 一次性下发两个 CR，controller 并行对账、**互不读取对方状态**（无跨 CR 门禁）——「先驱动后组件」由 **init 容器门禁**保证：kubelet-plugin 的 initContainer 跑 `nvidia-validator COMPONENT=driver WITH_WAIT=true`（golden spec:637-644），驱动未就绪则 init 重试、主容器不启动（Pod 停在 `Init`），就绪后自动续上；另有端到端探针 **`state-dra-validation` DaemonSet**（adminAccess ResourceClaim 向 DRA driver 索要 1 张 GPU 跑校验，「validator 可调度 ⟺ DRA 链路可用」，`manifests/state-dra-validation/`）；最终结果汇总进 `GPUCluster status.conditions`（`conditions/gpucluster.go:43`）。
   - **「谁装谁」分工**：helm 装「operator 与 CR」（引导一次）→ **operator 装「组件」**（state manager 从内嵌模板渲染 Deployment/DaemonSet/DeviceClass/RBAC/VAP 后直接 apply——golden 产物 `gpucluster-dra-driver-full-spec.yaml`：1 个 CR 渲染出 3 ClusterRole+1 DaemonSet+1 Deployment+5 DeviceClass+4 Role+3 SA+1 VAP，纯用户态无需安装器）→ **Driver DaemonSet 装「驱动」**（唯一的特权安装器，因为要写宿主内核）→ kubelet 只是按普通语义拉镜像运行。
3. **compute-domain-controller** 扫描节点设备，发布 **ResourceSlice** 写入 **kube-apiserver**——这是模式 B 的资源上报通道（取代模式 A 的 device-plugin gRPC；GPUCluster spec 仅 `daemonsets/dcgm/dcgmExporter/draDriver/hostPaths` 五字段，不部署 device-plugin/gfd/validator）。
4. **宿主机镜像**预置 **container-toolkit + CDI 配置**（containerd `enable_cdi=true`），运行时具备设备注入能力——模式 B 下 operator 不管 toolkit，阶段 D 的 CDI 注入链依赖这一预置。
5. **GPUCluster** 的 `dcgm/dcgmExporter` 字段渲染 **DCGM hostengine/exporter**，输出 GPU 指标供观测与 planner 决策。
6. **（兼容参考：模式 A = `ClusterPolicy` CR，与 GPUCluster 互斥）**经典栈走 device-plugin：operator 拉 driver/toolkit/device-plugin/validator/gfd operands，资源经 device-plugin gRPC 上报 kubelet。本链路主推模式 B，模式 A 仅作不支持 DRA 的旧集群回退。

> ⚠️ chart 渲染的 `GPUCluster`/`NVIDIADriver` CR 归 helm 管：`resource-policy: keep` 只防删除，`helm upgrade` 会按 values 覆盖 CR——深度定制优先写自定义 values 文件，手改 CR 只是应急。
>
> **注意：gpu-operator 运行期不调用 helm。** helm 仅引导一次（CRD+CR+operator 本体）；operand 的渲染由 controller 用镜像内嵌模板完成（`/opt/gpu-operator/manifests/state-{driver,dra-driver,dcgm,dcgm-exporter,dra-validation}`，`manager.go:126-144`），直接 apply 到 apiserver——operands 不是 helm release，集群里不存在 operand 的 release secret。
>
> 决策树：集群支持 DRA？→ 否：模式 A；是：模式 B → operator 管驱动？→ 是：B1（NVIDIADriver CRD 必开）/ 否：B2（宿主机预装）。

**grove MNNVL 分组逻辑（`computedomain.go:247-300` + `mnnvl/helpers.go`）**：①筛候选——只收**有 GPU 申请**的 clique（非 GPU 跳过，防孤儿 CD）；②就近解析——`grove.io/mnnvl-group` 按 PCLQ→PCSG→PCS 三层取**最近存在者**（值 "none" 也算命中=显式退出）；③同名去重成组；④每个 expected replica × 每个 group 渲染一个 CD（弹性域 + claim 注入）。改分组=改/删注解一行 YAML，直接切换 KV 走 NVLink 还是 RDMA。
7. **topograph node-data-broker**（DaemonSet）采集节点 NVLink clique ID，写成 annotation 交给 **topograph API server**。
   - 机制实证：broker 在节点上执行 `nvidia-smi --query-gpu=fabric.clusterUuid,fabric.cliqueId`（`pkg/accelerator/nvidia_smi.go:26`），`mergeNodeAnnotations` 写出如 `accelerator.topograph.run/domain: nvl2` 的节点 annotation（`main.go:221`）。
   - 消歧（两个「clique」职责 + 两条写入路径）：①**发现面**：topograph broker 经 nvidia-smi 读硬件 clique → annotation/拓扑，供调度放置（物理静态域）；②**运行面**：dra-driver compute-domain-daemon/kubelet-plugin 在节点加入 ComputeDomain 时**也写节点 label**——`resource.nvidia.com/computeDomain=<cd-uid>` 与 **`resource.nvidia.com/computeDomain.cliqueID=<id>`**（`cmd/compute-domain-daemon/cdclique.go:213`、`main.go:525`），标记节点实时 CD 成员与 clique 号（controller 侧 `cdstatus.go` 读这些 label 维护 CD status）；②→①衔接：topograph DRA provider 支持从节点 label 读 accelerator domain（默认 key `nvidia.com/gpu.clique`，可配置为上述 CD cliqueID label）——「CD clique→label→topograph」链路存在但 key 需配置对齐。dra-driver **不写 annotation**（无命中），但 **label 会写**。
8. **topograph node-observer** 聚合节点/Pod 变更，触发 `POST /v1/generate`，API server 调 provider（含 **dra provider** 读 ResourceSlice）合成规范化拓扑。
9. **topograph k8s engine** 把拓扑写成 `fabric.topograph.run` 节点 label，**volcano hypernode-controller-manager** 由此维护 **HyperNode** 树，**grove clustertopology controller** 通过 `ClusterTopologyBinding` 把拓扑域（rack 等）映射到同一批 label key。
10. **dynamo-operator** 的 `crd-apply` 子命令安装 **DGD CRD**，等待用户提交。

## 阶段 B：部署期（控制面翻译）

11. 用户提交 **DynamoGraphDeployment**，**dynamo-operator** DGD controller watch 到变更。
12. **dgd_grove_workloads_reconciler** 把 DGD 翻译成 **PodCliqueSet**（prefill leader/workers、decode、router 各成 PodClique，附 `grove.io/mnnvl-group` 注解与拓扑约束）。
13. **grove PCS controller** 展开副本与启动依赖（`startsAfter`），生成 **PodClique/PCSG** 对象。
14. PCS 渲染的 Pod 携带 **ResourceClaim/ResourceClaimTemplate** 参数，**dra-driver webhook** 对 DeviceClaim 的 nvidia 参数做准入校验（`/validate-resource-claim-parameters`），放行后写入 kube-apiserver。
15. **grove PodGang controller** 把每个副本聚合为 **PodGang**（`minAvailable` 全有或全无），交给调度层。
16. **grove auto-MNNVL** 读到 mnnvl-group 注解，preflight 校验 ComputeDomain CRD 后按「group × replica」创建 **ComputeDomain** 写入 **kube-apiserver**。
   - 前提：operator 配置 `config.network.autoMNNVLEnabled=true`（**默认 false**，`operator/charts/values.yaml:136`）。传统路径下 ComputeDomain 由**人手动创建**（dra-driver demo 样例：`spec.numNodes` + `channel.resourceClaimTemplate`）并手动接 `resourceClaims`——auto-MNNVL 的价值就是把这两步自动化。
   - **粒度模型**：CD 总数 = `PCS.replicas × MNNVL 组数`；命名 `{pcs-name}-{replica-index}-{group-name}`（`auto-mnnvl.md:85`）。一个完整推理栈 = 1 个 PCS；`replicas` = 独立副本数（每副本独立 PodGang + 独立 CD）。隔离保证：副本间 NVLink 域互不相通（多实例互不干扰）；同副本内不同 group 不同 CD——**CD 边界即 IMEX 通道边界，直接决定 KV 传输路径**：prefill+decode 同 group（同 CD）→ NIXL over NVLink/IMEX 跨节点直传（GB200/GB300 单域最优，`overview.md:302`）；不同 group（跨 CD）→ 默认 K8s 隔离阻断 Pod 间 NVLink，NIXL 回退 UCX/RDMA（`overview.md:76`）。单域 NVL72 场景通常把 prefill+decode 划进同一 group 吃满 NVLink 带宽，池超出域容量才分组走 RDMA；组内 TP/EP 集合通信是 CD 的另一用途。注解放 PCS/PCSG/PCLQ 任一层只决定"谁入组"，同名 group 共享该 replica 的 CD。**mnnvl-group 不改变扩缩行为**：prefill/decode 作为独立 PCSG 各自按 HPA 独立扩缩（PD 分离核心价值）；组内扩缩对 CD 无感——grove 创建 CD 时设 `numNodes=0` 弹性域（`computedomain.go:502-505`）+ IMEX daemon 不等 peer 即启动，新 Pod 入域即自动加入；replica 级扩缩才增删 CD（scale-out 建 `my-workload-N-{group}`，scale-in 删，finalizer 防手删）。**replica = 整套推理栈的完整拷贝**（prefill+decode+router 全套各一份，独立 PodGang/CD）：replica 级扩缩 = 增删整套拷贝的份数（池实例数变化，planner 决策）；组内级扩缩 = 只动某副本内某组件的 Pod 数（如 prefill-worker 4→6，池实例数不变，PCSG HPA 决策）。同/分 group 的权衡：同 group=KV 走 NVLink（带宽最优）但共享 fabric 预算；分 group=KV 走 RDMA 但扩缩与预算完全解耦——单域内同组，超域分组。
17. **grove volcano backend** 写 **Volcano PodGroup**：`MinMember = PodGang.minAvailable`、`SubGroupPolicy = 各角色 subGroupSize`（`grove/operator/internal/scheduler/volcano/backend.go:122-123`），并给 Pod 打 `schedulerName: volcano`。
18. **compute-domain-controller** watch 到新 **ComputeDomain**，准备成员名单与通道预算。

## 阶段 C：调度期（放量决策，volcano 四组件协作）

19. **grove volcano backend** 创建的 **Volcano PodGroup**（`MinMember = PodGang.minAvailable`、`SubGroupPolicy = 各角色 subGroupSize`）先被 **volcano webhook-manager** 准入校验并填充默认值，通过后写入 **kube-apiserver**。
20. **volcano controller-manager** 的 podgroup 控制器 watch 到 PodGroup，确认其所属 **Queue** 存在后把状态从 Pending 推进为 Inqueue，queue 控制器同步更新 **Queue** 的聚合状态。
21. **vc-scheduler** 开 session 抓取 Inqueue 的 **PodGroup**，先经 **Queue** 排序（proportion/drf 插件定份额）。
22. **gang 插件**校验 MinMember 与各 subGroupSize 能否凑齐，凑不齐整组挂起——「全有或全无」在调度器内部的落点。
23. **predicates 插件**过滤候选节点后，**network-topology-aware 插件**按 **HyperNode** 树打分（权重键 `hypernode.binpack.cpu/memory`，偏好同 HyperNode/最近公共祖先装箱）——HyperNode 树由 **hypernode-controller-manager**（阶段 A 第 9 步）持续维护，打分后再由 **nodeorder** 细排。
24. **vc-scheduler** 在 `DynamicResourceAllocation=true` feature gate 下自读 **ResourceSlice**，校验候选节点 GPU 数量与拓扑满足 Pod 的 **ResourceClaim**——Pod 的 schedulerName 是 volcano，kube-scheduler 不经手，DRA 判断由 volcano 自己完成。
25. **vc-scheduler** gang 全体通过后执行 bind，把 Pod→Node 绑定写回 **kubelet**。

## 阶段 D：节点装配期（起容器前）

26. **kubelet** 对每个 Pod 发起 gRPC **`NodePrepareResources`**，调到 **gpu-kubelet-plugin**。
27. **gpu-kubelet-plugin** 读 checkpoint 中该 Claim 的 DeviceAllocationState，生成 **CDI spec**（qualified name `nvidia.com/gpu=<uuid>`）写入 CDI registry，PreparedDevices 返回 **kubelet**。
28. **compute-domain-kubelet-plugin** 按 clique 拉起 **IMEX daemon**（per-CD 或同节点共享），daemon 分配 **IMEX channel**，插件将其追加为第二条 **CDI 条目**写入同一 registry。
29. **kubelet** 把 CDI 设备名清单填入容器 spec，经 CRI 交给 **containerd**。
30. **containerd** 解析 CDI registry（nvidia-container-toolkit hook），挂载 `/dev/nvidia*` + IMEX channel，**kubelet** 随即启动容器。
31. **dynamo worker**（trtllm/vllm/sglang 进程）初始化 NCCL，经 **MNNVL fabric** 完成跨节点集合通信。

## 阶段 E：运行期（流量与状态）

32. 客户端请求先经 **inference-gateway**（`deploy/inference-gateway`，Gateway API 网关）转发到服务入口。
33. **dynamo frontend** 开始监听请求，转交 **router**。
34. **kv_state_agent** 从各 worker 采集 KV cache 状态上报 **router**，router 做 KV-aware 路由（prefill → decode 分发）。
35. **dcgm-exporter**（gpu-operator operand）持续输出 GPU 指标，由 **deploy/observability** 栈（Prometheus/Grafana）聚合，供观测与 planner 决策。

## 阶段 F：弹性闭环

36. **planner** 分析吞吐/SLA 指标，决定扩缩并写回 **DGD** 副本数。
37. **dynamo-operator** 感知 DGD 变更，回到第 12 步：**grove** 重新生成工作负载与新 PodGang → 重复阶段 C/D，新实例走完整条调度+装配链。

---

## 全链一览图

```mermaid
flowchart LR
    subgraph A[初始化]
        GO[gpu-operator] --> DRV[NVIDIADriver→DriverDaemonSet + GPUCluster→dra-driver<br/>模式B 主线（模式A: ClusterPolicy 仅回退）]
        GO --> DRAD[dra-driver]
        NDB[broker] --> NO[observer] --> TAS[topograph API] --> ENG[k8s engine] --> LB[节点label] --> HN[HyperNode/ClusterTopology]
    end
    subgraph B[部署]
        U[用户] --> DGD[DynamoGraphDeployment] --> DOP[dynamo-operator] --> PCS[PodCliqueSet]
        PCS --> PG[PodGang] --> CD[ComputeDomain] & VPG[Volcano PodGroup]
    end
    subgraph C[调度]
        VPG --> WH[webhook-manager<br/>准入校验] --> APIS[kube-apiserver]
        APIS --> CM[controller-manager<br/>PodGroup Pending→Inqueue]
        CM --> VS[vc-scheduler<br/>Queue→gang→HyperNode打分→DRA校验] --> BIND[bind] --> KL[kubelet]
        HN -.->|HyperNode 树| VS
        CD --> CDC[compute-domain-controller]
    end
    subgraph D[装配]
        KL --> NPR[NodePrepareResources] --> GKP[gpu-kubelet-plugin] & CDKP[compute-domain-kubelet-plugin]
        CDKP --> IMEX[IMEX daemon/channel]
        GKP & CDKP --> CDIS[CDI spec] --> CT[containerd] --> WK[dynamo worker+NCCL/MNNVL]
    end
    subgraph E[运行]
        U2[client] --> IGW[inference-gateway] --> FE[frontend] --> RT[router]
        KVA[kv_state_agent] --> RT
        PL[planner]
    end
    PL -.->|写 DGD| DGD
```

## 关键内部概念速查（L2）

| 概念 | 所属 | 作用 |
|---|---|---|
| `PodCliqueSet / PodClique / PCSG / PodGang` | grove | 多组件编排 → 调度中立 gang |
| `PodGroup.spec.MinMember + SubGroupPolicy` | volcano 1.14 | gang 成员数 + 角色子组 |
| `HyperNode` CRD | volcano | 层级网络拓扑（树） |
| `fabric.topograph.run` label | topograph | 节点拓扑事实来源 |
| `ComputeDomain`（`resource.nvidia.com`） | k8s-dra-driver-gpu | MNNVL 域生命周期 |
| `ResourceSlice / ResourceClaim` | K8s DRA | 设备分配协议 |
| `NodePrepareResources` gRPC | kubelet ↔ dra-driver | 节点侧资源准备入口 |
| CDI spec（`nvidia.com/gpu=uuid`、IMEX channel 条目） | dra-driver → containerd | 设备/通道注入标准 |
| IMEX daemon / channel | k8s-dra-driver-gpu | 跨节点 NVLink 通道 |
| `grove.io/mnnvl-group` 注解 | grove | MNNVL 分组 opt-in |
| `DynamicResourceAllocation` feature gate | volcano | vc-scheduler 自己处理 DRA 调度（schedulerName=volcano 时 kube-scheduler 不经手） |
| `NVIDIADriver` CR（nvidia.com/v1alpha1） | gpu-operator | 独立的驱动安装生命周期（三 CRD 分立：ClusterPolicy/NVIDIADriver/GPUCluster；模式 B 下 B1=operator 管驱动，B2=宿主机预装 driver.enabled=false） |

---

## 附：未入主链的组件清单（按仓库，避免遗漏）

| 仓库 | 组件 | 为何不在主链 |
|---|---|---|
| volcano | `agent` / `agent-scheduler` | 节点侧混部/超卖/QoS 增强，gang 推理链路不经手 |
| volcano | `network-qos` | 网络 QoS 场景专用 |
| volcano | `cli`（vcctl） | 运维 CLI |
| grove | `cert` controller | 证书轮转等 plumbing，不含业务语义 |
| grove | `kai / kueue / kube / lpx` 调度后端 | 与 volcano 平行的可插拔备选；**lpx 后端不能直接接 volcano**——LPX Pod 走自带 `lpx-scheduler`（LPUPipelineRequest/CommitFence 等独立 contract，拒绝 Grove 拓扑约束），仅能经 `fallbackPodGang` 把非 LPX PodGang 转给 volcano 混跑（`grove/operator/internal/scheduler/lpx/backend.go:41,73,141`） |
| grove | `cli-plugin`、`install-crds` | CLI / 安装工具 |
| dynamo | **lpx controller**（`internal/controller/lpx`：checkpoint/model 下载、cyborg placement） | **grove 链路的替代编排模式**，与 `dgd_grove_workloads_reconciler` 二选一 |
| dynamo | `dgdr-run-publisher` | DGDRun Job 的状态上报 sidecar |
| dynamo | `dgd-apply-overrides` | 运维子命令（覆盖下发） |
| dynamo | `global-discovery-mcs`、`global_router`、`global_planner` | 多集群部署才启用 |
| dynamo | `power-agent` | 节点功耗治理，可选 |
| dynamo | `pre-deployment`、`utils`、`mocker/profiler/replay/aisimulate` 等 | 部署工具与研发组件 |
| gpu-operator | `migManager`、`gds`、`gdrcopy`、`vgpuManager/vgpuDeviceManager`、`vfioManager`、`kataManager/sandboxDevicePlugin/ccManager`、`nodeStatusExporter` | 按需启用的 operands（本链路不涉及 MIG/虚拟化/GDS） |
| gpu-operator | `manage-crds`、`must-gather`、`cleanup-gpuclusters`、`gpu-operator-certification`、`gpuop-cfg` | 安装/运维工具 |
| topograph | `kwok-nodes` | 测试工具 |
| k8s-dra-driver-gpu | （无遗漏） | 5 个 cmd 全部入链（compute-domain-daemon 以 IMEX daemon 形式并入第 28 步） |

---

## 模拟试验台（无真卡验证控制面全链）

`simtest/` 目录提供 8 个脚本，在本机 kind 集群上复现阶段 A–E 的控制面行为（KWOK 假节点、伪造 DRA 可行）：

| 脚本 | 覆盖阶段 |
|---|---|
| `10-cluster.sh` | 阶段 0：K8s 1.37 + DRA API + containerd CDI |
| `20-fake-gpu-nodes.sh` | 阶段 A：KWOK 假 GPU 节点（2 racks，含污点/容量 patch） |
| `30-topology.sh` | 阶段 A 第 9 步：HyperNode 树 |
| `40-volcano.sh` | 阶段 C：volcano 四组件 + DRA gate + topology 插件 |
| `50-grove.sh` | 阶段 B：grove operator（本地构建镜像，启用 volcano 后端） |
| `70-workload.sh` | 阶段 B/C：正常 PCS + gang 反例 PCS |
| `80-verify.sh` | 全链验证清单 |
| `90-teardown.sh` | 清理 |

2026-12-25 实测：PCS→PodGang→PodGroup 转换、gang 全体调度、gang 反例（可调度 Pod 被扣住）、HyperNode 打分（score 日志）、binpack 集中放置全部通过。踩坑细节见 `simtest/README.md`。不可模拟部分：NCCL/MNNVL/IMEX、真实 GPU 计算（需真机）。
