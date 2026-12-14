#!/usr/bin/env bash
# Cluster state timeline every 15s: nodes (with compute type) and pods (with node and status).
# Usage: KUBECONFIG=... ./snapshot.sh > timeline.log
while true; do
  echo "=== $(date -u +%H:%M:%S)"
  kubectl get nodes --no-headers -o custom-columns='N:.metadata.name,TYPE:.metadata.labels.eks\.amazonaws\.com/compute-type,ITYPE:.metadata.labels.node\.kubernetes\.io/instance-type,READY:.status.conditions[?(@.type=="Ready")].status' 2>&1 | sed 's/^/node /'
  kubectl get pods -A --no-headers -o custom-columns='NS:.metadata.namespace,P:.metadata.name,S:.status.phase,NODE:.spec.nodeName' 2>&1 \
    | grep -vE '^kube-system +(aws-node|kube-proxy|eks-pod-identity)' | sed 's/^/pod  /'
  sleep 15
done
