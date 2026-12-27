#!/usr/bin/env bash
# flow.md 阶段 B：grove operator（源码构建安装——OCI chart 各版本已 404，勿用）
# 实测要点：CRD 超大(>262KB)必须 create 不能 apply；需启用 volcano 调度后端
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
GROVE_OP="$DIR/../grove/operator"

# 1) 构建三镜像（operator / install-crds / initc，首次约 3-5 分钟）
( cd "$GROVE_OP" && make docker-build )
# 2) 载入 kind
kind load docker-image grove-operator:v0.1.0-dev grove-install-crds:v0.1.0-dev grove-initc:v0.1.0-dev --name nv72-sim

# 3) 手工安装 CRD（剥掉可能超限的注解；已存在则跳过）
for f in "$GROVE_OP"/api/core/crds/*.yaml "$DIR/../grove/scheduler/api/core/v1alpha1/crds/*.yaml"; do
  out="/tmp/crd_$(basename "$f")"
  python3 - "$f" "$out" << 'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
d.get('metadata', {}).pop('annotations', None)
yaml.safe_dump(d, open(sys.argv[2], 'w'), sort_keys=False)
PY
done
for f in /tmp/crd_*.yaml; do
  name=$(kubectl get -f "$f" -o jsonpath='{.metadata.name}' 2>/dev/null || true)
  if [ -z "$name" ]; then kubectl create -f "$f"; else echo "CRD $name 已存在，跳过"; fi
done

# 4) 安装本地 chart（values-grove.yaml 启用 volcano 调度后端）
helm upgrade -i grove "$GROVE_OP/charts" -n grove-system --create-namespace \
  -f "$DIR/values-grove.yaml" --wait --timeout 8m
kubectl -n grove-system get pods -o wide | awk '{print $1,$2,$3,$7}'
