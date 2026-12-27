# nv72 模拟试验台（无真实 GPU 跑通 37 步主链的控制面）

KWOK = Kubernetes WithOut Kubelet：不启动真实 kubelet/容器，由控制器直接维护 Node/Pod 状态，
调度器把假节点当真节点。Pod 提交到假节点后由 KWOK 伪装成 Running，因此可验证完整调度决策链。

## 脚本 → flow.md 步骤映射

> **执行顺序（按依赖）：`10 → 20 → 40 → 30 → 50 → 70 → 80`（30 需 volcano 的 HyperNode CRD，故排在 40 后）**

| 顺序 | 脚本 | 干什么 | 对应 flow.md |
|---|---|---|---|
| 1 | `10-cluster.sh` | kind 集群（实测 K8s 1.37，DRA API + containerd CDI） | 阶段 0 |
| 2 | `20-fake-gpu-nodes.sh` | KWOK + 4 个假 GPU 节点（2 racks，含污点+容量 patch） | 阶段 A 第 4/5 步 |
| 3 | `40-volcano.sh` | volcano 四组件 + DRA gate + network-topology-aware 插件 | 阶段 C 第 19-25 步 |
| 4 | `30-topology.sh` | HyperNode 拓扑树（模拟 topograph→hypernode-controller 产物） | 阶段 A 第 9 步 |
| 5 | `50-grove.sh` | grove operator（源码构建 + 本地 chart，启用 volcano 后端） | 阶段 B 第 13-15 步 |
| 6 | `70-workload.sh` | 提交 2 个 PCS（正常 + gang 反例） | 阶段 B 第 12 步 + 阶段 C |
| 7 | `80-verify.sh` | 全链路验证清单 | 阶段 B/C/D/E |
| 8 | `90-teardown.sh` | 删集群 | - |

## 已知边界（无法模拟）

- 第 31 步 NCCL/MNNVL/IMEX：`compute-domain-daemon` 需要真驱动
- gpu-operator driver/toolkit operands：需要真内核
- 真实吞吐指标：planner 需喂 mocker 数据（dynamo 自带组件）
- dynamo-operator 未装：用 PCS 直接替代第 12 步（DGD→PCS 翻译）

## 实测踩坑记录（2026-12-25 已全部踩过并修复）

1. **KWOK 顺序**：先 `kwok.yaml + stage-fast.yaml` 再建节点；stage 缺失或后装时，存量节点永不 Ready。
2. **假节点污点**：假节点 Ready 后，volcano/grove 的 Deployment 会被默认调度器放到假节点上被 KWOK 伪装 Running（无日志、webhook EOF）。必须打 `nv72.io/fake=true:NoSchedule`，工作负载 Pod 显式 toleration（pcs-*.yaml 已含）。
3. **KWOK 容量覆盖**：node-initialize 模板会把 capacity 重置为默认 1k CPU，Ready 后需重新 patch（脚本已含）。
4. **grove OCI chart 失效**：`oci://ghcr.io/ai-dynamo/grove/grove-charts` 各版本均 404，改源码构建：`cd grove/operator && make docker-build` + `kind load` + 本地 chart（`operator/charts`）。
5. **grove CRD 太大**：`podcliques/podcliquesets.grove.io` schema >262KB，kubectl apply 的 last-applied 注解会爆，须用 `kubectl create`（或 `apply --server-side`）。
6. **grove 默认不启用 volcano 后端**：需 `-f values-grove.yaml`（config.scheduler.profiles 加 volcano），否则 admission 拒绝 schedulerName=volcano 的 PCS。
7. **HyperNode CRD 组名**：是 `topology.volcano.sh/v1alpha1`，不是 scheduling.volcano.sh。
8. **volcano admission webhook**：装完立即 apply 会 EOF（init 证书未就绪），等 10s 重试。

## 本次实测结果

| 验证项 | 结果 |
|---|---|
| PCS→PodGang→PodGroup(minMember=4/3) 自动转换 | ✅ |
| gang 全体调度：nv72-sim 4 Pod 一起 Running | ✅ |
| gang 反例：不可满足的 big-worker 把可调度的 router 一起扣 Pending（Inqueue） | ✅ |
| HyperNode 拓扑打分：subJob `Allocate to hyperNode success`，score 可见 | ✅ |
| binpack：nv72-sim 4 Pod 集中在单节点 nv-a2 | ✅ |
