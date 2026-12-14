#!/usr/bin/env bash
# Step 3: deploy the healthy v1 of the sample app (2 replicas) on regular nodes.
set -euo pipefail
source "$(dirname "$0")/env.sh"
render "$ROOT_DIR/k8s/app/shop-api.yaml" | kubectl apply -f -
kubectl -n shop rollout status deploy/shop-api --timeout=300s
kubectl -n shop get pods -o wide
