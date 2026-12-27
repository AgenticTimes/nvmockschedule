#!/usr/bin/env bash
# flow.md 阶段 C：volcano 四组件（webhook/controller/scheduler/hypernode-controller）
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$DIR/../volcano/installer/helm/chart/volcano"
helm upgrade -i volcano "$REPO" -n volcano-system --create-namespace \
  -f "$DIR/values-volcano.yaml" --wait --timeout 10m
kubectl get pods -n volcano-system
