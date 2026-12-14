#!/usr/bin/env bash
# Step 4: IAM (Pod Identity -> Bedrock only), network policy enforcement, then the agent in a Nitro Sandbox.
set -euo pipefail
source "$(dirname "$0")/env.sh"

echo "== IAM role for the agent (Bedrock invoke only)"
if ! aws iam get-role --role-name "$AGENT_ROLE_NAME" >/dev/null 2>&1; then
  aws iam create-role --role-name "$AGENT_ROLE_NAME" \
    --assume-role-policy-document "file://$ROOT_DIR/infra/iam/pod-identity-trust.json" >/dev/null
fi
aws iam put-role-policy --role-name "$AGENT_ROLE_NAME" --policy-name bedrock-invoke \
  --policy-document "file://$ROOT_DIR/infra/iam/bedrock-invoke-policy.json"

echo "== Network policy enforcement + CIDRs for the egress allow-list"
kubectl apply -f "$ROOT_DIR/k8s/agent/enable-network-policy.yaml"
SVC_CIDR=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --query 'cluster.kubernetesNetworkConfig.serviceIpv4Cidr' --output text)
VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --query 'cluster.resourcesVpcConfig.vpcId' --output text)
export VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --region "$AWS_REGION" --query 'Vpcs[0].CidrBlock' --output text)
BASE=${SVC_CIDR%.*/*}                     # 10.100.0.0/16 -> 10.100.0
export COREDNS_CIDR="${BASE}.10/32" KUBE_API_SERVICE_CIDR="${BASE}.1/32"
echo "service=$SVC_CIDR dns=$COREDNS_CIDR api=$KUBE_API_SERVICE_CIDR vpc=$VPC_CIDR"

echo "== Agent namespace, RBAC, Pod Identity association"
kubectl apply -f "$ROOT_DIR/k8s/agent/rbac.yaml"
if ! aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
     --namespace agentic-ops --service-account ops-agent --query 'associations[0]' --output text | grep -q a-; then
  aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
    --namespace agentic-ops --service-account ops-agent \
    --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${AGENT_ROLE_NAME}" >/dev/null
  # The Pod Identity webhook only injects credentials into pods created after it sees the association.
  echo "waiting 30s for the new Pod Identity association to propagate"; sleep 30
fi

echo "== Egress policy, then the agent"
render "$ROOT_DIR/k8s/agent/network-policy.yaml" | kubectl apply -f -
render "$ROOT_DIR/k8s/agent/deployment.yaml" | kubectl apply -f -
kubectl -n agentic-ops rollout status deploy/ops-agent --timeout=600s
kubectl -n agentic-ops get pods -o custom-columns='NAME:.metadata.name,STATUS:.status.phase,RUNTIME:.spec.runtimeClassName,NODE:.spec.nodeName'
