# nvmockschedule

NVIDIA 多机推理栈（GB200 NVL72，模式 B = GPUCluster/DRA）的：
1. **端到端业务链文档** —— 37 步「上游组件 + 动作 → 下游组件」完整链
2. **无真卡模拟试验台** —— kind + KWOK 假 GPU 节点，真实运行 volcano/grove 全套控制面，验证 gang 调度 / HyperNode 拓扑打分 / binpack

## 文档

| 文件 | 内容 |
|---|---|
| `flow.md` | 37 步完整业务链（阶段 A 初始化 → B 部署 → C 调度 → D 节点装配 → E 运行 → F 弹性闭环），含组件级 mermaid 图、L2 内部概念速查、模式 A/B 对照、未入链组件清单 |
| `mockrun.md` | 模拟方法论：KWOK 机制、组件替代矩阵、正确执行顺序、验证矩阵（实测对照）、8 条踩坑记录、真机差异清单 |

## 无卡模拟快速开始

### 前置

```bash
# 1) 克隆 6 个上游仓库到同级目录（脚本按 ../<repo> 相对路径引用）
git clone --depth 1 https://github.com/volcano-sh/volcano
git clone --depth 1 https://github.com/ai-dynamo/grove          # grove operator 源码构建用
git clone --depth 1 https://github.com/NVIDIA/gpu-operator
git clone --depth 1 https://github.com/NVIDIA/k8s-dra-driver-gpu
git clone --depth 1 https://github.com/ai-dynamo/dynamo
git clone --depth 1 https://github.com/NVIDIA/topograph

# 2) 工具：docker(kind 底座) / kind / kubectl / helm / go（grove 构建用）
```

### 执行（顺序有依赖，勿乱）

```bash
cd simtest
./10-cluster.sh        # kind 集群（DRA API + containerd CDI）
./20-fake-gpu-nodes.sh # KWOK + 4 假 GPU 节点（2 racks，污点+容量 patch）
./40-volcano.sh        # volcano 四组件 + DRA gate + topology 插件
./30-topology.sh       # HyperNode 拓扑树（依赖 40 的 CRD）
./50-grove.sh          # grove operator（源码构建，启用 volcano 后端）
./70-workload.sh       # 提交 PCS（正常 + gang 反例）
./80-verify.sh         # 全链验证清单
./90-teardown.sh       # 清理
```

实测可验证：PCS→PodGang→PodGroup 转换、gang 全体调度、gang 反例（可调度 Pod 被扣住）、
HyperNode 打分（score 日志）、binpack 集中放置。不可模拟：NCCL/MNNVL/IMEX、真实 GPU 计算。

## 仓库结构

```text
flow.md            业务链主文档
mockrun.md         模拟运行手册
simtest/           可执行试验台（脚本 + manifests + values + README）
  ├── 10/20/30/40/50/70/80/90-*.sh
  ├── manifests/   fake-nodes / hypernodes / pcs-volcano / pcs-pending
  ├── values-volcano.yaml   DRA gate + network-topology-aware 插件配置
  └── values-grove.yaml    grove 启用 volcano 调度后端
```

上游仓库与 tag 锚定：volcano v1.16.1 / dynamo v1.8.0 / topograph v1.3.0 /
k8s-dra-driver-gpu v25.12.0 / gpu-operator v26.7.3 / grove v0.2.2-beta1（详见 flow.md §0.1）。
