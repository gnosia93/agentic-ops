#!/usr/bin/env bash
# Delete everything this demo created, so billing stops.
set -uo pipefail
source "$(dirname "$0")/env.sh"
for id in $(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
              --query 'associations[].associationId' --output text 2>/dev/null); do
  aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" --association-id "$id" >/dev/null
done
kubectl delete namespace shop agentic-ops --ignore-not-found --wait=true
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --wait
aws iam delete-role-policy --role-name "$AGENT_ROLE_NAME" --policy-name bedrock-invoke 2>/dev/null
aws iam delete-role --role-name "$AGENT_ROLE_NAME" 2>/dev/null
for repo in shop-api ops-agent; do
  aws ecr delete-repository --region "$AWS_REGION" --repository-name "agentic-ops/$repo" --force >/dev/null 2>&1
done
rm -f "$ROOT_DIR/.build.env"
echo "cleanup done"
