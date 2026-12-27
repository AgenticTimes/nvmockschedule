#!/usr/bin/env bash
# flow.md 阶段 B/C/D：提交工作负载（等价 DGD→PCS），观察 gang 调度
set -euo pipefail
DIR="$(dirname "$0")"
kubectl apply -f "$DIR/manifests/pcs-volcano.yaml"
kubectl apply -f "$DIR/manifests/pcs-pending.yaml"
sleep 8
kubectl get pcs,podgang,podgroup,pod -o wide 2>/dev/null || true
echo "--- 按 PodGang 视角 ---"
kubectl get podgang -o custom-columns='NAME:.metadata.name,MIN:.spec.minAvailable' 2>/dev/null || true
