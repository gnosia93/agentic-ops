#!/usr/bin/env bash
# Step 5: simulate a bad release.  Usage: 05-inject-fault.sh [oom|crash|bad-image]
set -euo pipefail
source "$(dirname "$0")/env.sh"
case "${1:-oom}" in
  oom)       kubectl -n shop set env deploy/shop-api APP_VERSION=v2 FAULT=memleak CACHE_MAX_MB=0
             CAUSE="v2: enable product cache (CACHE_MAX_MB=0 means unbounded)";;
  crash)     kubectl -n shop set env deploy/shop-api APP_VERSION=v3 FAULT=crash
             CAUSE="v3: new payment integration";;
  bad-image) kubectl -n shop set image deploy/shop-api shop-api="${SHOP_API_IMAGE%:*}:v4-typo"
             CAUSE="v4: release with wrong image tag";;
  *) echo "usage: $0 [oom|crash|bad-image]"; exit 1;;
esac
kubectl -n shop annotate deploy/shop-api kubernetes.io/change-cause="$CAUSE" --overwrite
echo "fault injected: $CAUSE"
echo "watch it: scripts/06-watch.sh"
