#!/usr/bin/env bash
# Step 2: build the sample app and the agent images (linux/amd64) and push them to ECR.
set -euo pipefail
source "$(dirname "$0")/env.sh"
TAG="$(date +%Y%m%d-%H%M%S)"
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REGISTRY"
for repo in shop-api ops-agent; do
  aws ecr describe-repositories --region "$AWS_REGION" --repository-names "agentic-ops/$repo" >/dev/null 2>&1 ||
    aws ecr create-repository --region "$AWS_REGION" --repository-name "agentic-ops/$repo" >/dev/null
done
docker buildx build --platform linux/amd64 --provenance=false --push \
  -t "$REGISTRY/agentic-ops/shop-api:$TAG" "$ROOT_DIR/app/shop-api"
docker buildx build --platform linux/amd64 --provenance=false --push \
  -t "$REGISTRY/agentic-ops/ops-agent:$TAG" "$ROOT_DIR/agent"
cat > "$ROOT_DIR/.build.env" <<EOT
export SHOP_API_IMAGE=$REGISTRY/agentic-ops/shop-api:$TAG
export OPS_AGENT_IMAGE=$REGISTRY/agentic-ops/ops-agent:$TAG
EOT
echo "images pushed with tag $TAG (saved to .build.env)"
