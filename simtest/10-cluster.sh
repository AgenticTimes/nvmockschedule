#!/usr/bin/env bash
# flow.md 阶段 0：kind 集群（K8s 1.33, DRA API 开启, containerd CDI 打开）
set -euo pipefail
kind delete cluster --name nv72-sim >/dev/null 2>&1 || true
cat <<'CONF' | kind create cluster --name nv72-sim --config=-
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
featureGates:
  DynamicResourceAllocation: true
runtimeConfig:
  resource.k8s.io/v1beta1: "true"
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri"]
    enable_cdi = true
    cdi_spec_dirs = ["/etc/cdi", "/var/run/cdi"]
CONF
kubectl get nodes
