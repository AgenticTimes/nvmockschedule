#!/usr/bin/env bash
# flow.md 阶段 A 第 9 步：HyperNode 拓扑树（替代 topograph + hypernode-controller 的产物）
# 注意执行顺序：本脚本依赖 40-volcano 已安装（HyperNode CRD 由 volcano 提供）
set -euo pipefail
kubectl apply -f "$(dirname "$0")/manifests/hypernodes.yaml"
sleep 3
kubectl get hypernodes
