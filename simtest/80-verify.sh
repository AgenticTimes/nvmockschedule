#!/usr/bin/env bash
# flow.md 阶段 B/C 验证清单
set -uo pipefail
echo "=== [阶段A] 假 GPU 节点与拓扑 label ==="
kubectl get nodes -L fabric.topograph.run/rack,nvidia.com/gpu.present | grep -E 'nv-|NAME'
echo
echo "=== [阶段A] HyperNode 树 ==="
kubectl get hypernodes -o custom-columns='NAME:.metadata.name,TIER:.spec.tier,MEMBERS:.spec.members[*].selector' 2>/dev/null
echo
echo "=== [阶段C] Queue/PodGroup（gang）==="
kubectl get podgroup -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,MINMEMBER:.spec.minMember,SCHEDULED:.status.scheduled' 2>/dev/null || kubectl get podgroup
echo
echo "=== [阶段B] PodCliqueSet / PodGang ==="
kubectl get pcs 2>/dev/null
kubectl get podgang -o wide 2>/dev/null
echo
echo "=== [阶段D] Pod 分布（应集中在同一 rack 内 binpack）==="
kubectl get pods -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase' | grep -E 'nv72|NAME'
echo
echo "=== gang 反向验证：nv72-blocked 里 router 是否也被扣住 ==="
kubectl get pods -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase' | grep blocked || echo "(无 blocked pod = gang 生效)"
echo
echo "=== volcano scheduler 日志（HyperNode 打分痕迹）==="
SCHED=$(kubectl get pod -n volcano-system -l app=volcano-scheduler -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
[ -n "$SCHED" ] && kubectl logs -n volcano-system "$SCHED" 2>/dev/null | grep -iE 'hypernode|network-topology|gang' | tail -5 || echo "(scheduler pod 未找到)"
