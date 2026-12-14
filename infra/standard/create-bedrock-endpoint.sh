#!/usr/bin/env bash
# Standard mode: reach Bedrock through an interface VPC endpoint (PrivateLink).
#
# Why: DNS-based egress rules (ApplicationNetworkPolicy domainNames) are an EKS Auto Mode feature.
# On a Standard cluster the CRD is accepted but the domain rule is not enforced as an allow, so the agent
# cannot reach bedrock-runtime. With a VPC endpoint + private DNS, bedrock-runtime.<region>.amazonaws.com
# resolves to private IPs inside the VPC, which the policy's VPC-CIDR:443 rule already allows -
# and the pod still has no route to the internet at all.
set -euo pipefail
source "$(dirname "$0")/../../scripts/env.sh"
CLUSTER_NAME="${CLUSTER_NAME:-agentic-ops-std}"
SERVICE="com.amazonaws.${AWS_REGION}.bedrock-runtime"

VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --query 'cluster.resourcesVpcConfig.vpcId' --output text)
EXISTING=$(aws ec2 describe-vpc-endpoints --region "$AWS_REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=$SERVICE" \
            "Name=vpc-endpoint-state,Values=available,pending" \
  --query 'VpcEndpoints[0].VpcEndpointId' --output text)
if [ "$EXISTING" != "None" ]; then echo "endpoint already exists: $EXISTING"; exit 0; fi

VPC_CIDR=$(aws ec2 describe-vpcs --region "$AWS_REGION" --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)
# Private subnets of the cluster (one per AZ).
SUBNETS=$(aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name system --region "$AWS_REGION" \
  --query 'nodegroup.subnets[]' --output text)
SG=$(aws ec2 create-security-group --region "$AWS_REGION" --vpc-id "$VPC_ID" \
  --group-name "${CLUSTER_NAME}-bedrock-endpoint" --description "HTTPS from the VPC to the Bedrock runtime endpoint" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=project,Value=agentic-ops}]" \
  --query GroupId --output text)
aws ec2 authorize-security-group-ingress --region "$AWS_REGION" --group-id "$SG" \
  --protocol tcp --port 443 --cidr "$VPC_CIDR" >/dev/null
EP=$(aws ec2 create-vpc-endpoint --region "$AWS_REGION" --vpc-id "$VPC_ID" --vpc-endpoint-type Interface \
  --service-name "$SERVICE" --subnet-ids $SUBNETS --security-group-ids "$SG" --private-dns-enabled \
  --tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=project,Value=agentic-ops},{Key=Name,Value=${CLUSTER_NAME}-bedrock-runtime}]" \
  --query 'VpcEndpoint.VpcEndpointId' --output text)
echo "created $EP (sg $SG) in $VPC_ID, waiting until available..."
until [ "$(aws ec2 describe-vpc-endpoints --region "$AWS_REGION" --vpc-endpoint-ids "$EP" \
          --query 'VpcEndpoints[0].State' --output text)" = "available" ]; do sleep 10; done
echo "available: bedrock-runtime.${AWS_REGION}.amazonaws.com now resolves to private IPs in $VPC_CIDR"
