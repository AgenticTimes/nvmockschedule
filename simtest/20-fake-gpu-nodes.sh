#!/usr/bin/env bash
# flow.md 阶段 A 第 4/9 步：KWOK 注入 4 个假 GPU 节点 + 拓扑 label
# 实测坑位：
#   1. 必须先装 KWOK（kwok.yaml + stage-fast.yaml）再建节点，否则存量节点不被初始化
#   2. 假节点必须打 NoSchedule 污点，防止 volcano/grove 等真组件被默认调度器放到假节点上空转
#   3. KWOK 初始化模板会重置 capacity/allocatable，Ready 后要重新 patch
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
KWOK_VER=v0.7.0
kubectl apply -f "https://github.com/kubernetes-sigs/kwok/releases/download/${KWOK_VER}/kwok.yaml"
kubectl apply -f "https://github.com/kubernetes-sigs/kwok/releases/download/${KWOK_VER}/stage-fast.yaml"
kubectl -n kube-system rollout status deploy/kwok-controller --timeout=180s
kubectl apply -f "$DIR/manifests/fake-nodes.yaml"
kubectl wait --for=condition=Ready node/nv-a1 node/nv-a2 node/nv-b1 node/nv-b2 --timeout=120s
for n in nv-a1 nv-a2 nv-b1 nv-b2; do
  kubectl taint node "$n" nv72.io/fake=true:NoSchedule --overwrite >/dev/null
  kubectl patch node "$n" --subresource status --type=merge -p '{"status":{"capacity":{"cpu":"32","memory":"256Gi","pods":"110","nvidia.com/gpu":"4"},"allocatable":{"cpu":"31","memory":"250Gi","pods":"110","nvidia.com/gpu":"4"}}}' >/dev/null
done
kubectl get nodes -L fabric.topograph.run/rack
