#!/usr/bin/env bash
# Step 1: EKS Auto Mode cluster, Kubernetes 1.36 (required for Nitro Sandboxes). ~15-20 minutes.
set -euo pipefail
source "$(dirname "$0")/env.sh"
eksctl create cluster -f "$ROOT_DIR/infra/cluster.yaml"
echo "--- RuntimeClasses provided by Auto Mode (expect isolated-sandbox, confidential-sandbox):"
kubectl get runtimeclass
