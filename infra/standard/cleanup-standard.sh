#!/usr/bin/env bash
# Delete everything the Standard-mode path created: node group, launch template, cluster, AMI + snapshot,
# builder IAM role, and the agent's IAM role for this cluster. (ECR repos are shared; scripts/99-cleanup.sh removes them.)
set -uo pipefail
source "$(dirname "$0")/../../scripts/env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-agentic-ops-std}"
AGENT_ROLE_NAME="${CLUSTER_NAME}-ops-agent-bedrock"

for id in $(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
              --query 'associations[].associationId' --output text 2>/dev/null); do
  aws eks delete-pod-identity-association --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" --association-id "$id" >/dev/null
done
if aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name sandbox --region "$AWS_REGION" >/dev/null 2>&1; then
  aws eks delete-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name sandbox --region "$AWS_REGION" >/dev/null
  aws eks wait nodegroup-deleted --cluster-name "$CLUSTER_NAME" --nodegroup-name sandbox --region "$AWS_REGION"
fi
# Bedrock VPC endpoint + its security group (create-bedrock-endpoint.sh)
for ep in $(aws ec2 describe-vpc-endpoints --region "$AWS_REGION" \
              --filters "Name=tag:Name,Values=${CLUSTER_NAME}-bedrock-runtime" --query 'VpcEndpoints[].VpcEndpointId' --output text); do
  aws ec2 delete-vpc-endpoints --region "$AWS_REGION" --vpc-endpoint-ids "$ep" >/dev/null
  while aws ec2 describe-vpc-endpoints --region "$AWS_REGION" --vpc-endpoint-ids "$ep" \
          --query 'VpcEndpoints[0].State' --output text 2>/dev/null | grep -qiv deleted; do sleep 10; done
  echo "deleted $ep"
done
for sg in $(aws ec2 describe-security-groups --region "$AWS_REGION" \
              --filters "Name=group-name,Values=${CLUSTER_NAME}-bedrock-endpoint" --query 'SecurityGroups[].GroupId' --output text); do
  aws ec2 delete-security-group --region "$AWS_REGION" --group-id "$sg" && echo "deleted $sg"
done
aws ec2 delete-launch-template --region "$AWS_REGION" --launch-template-name "${CLUSTER_NAME}-sandbox" >/dev/null 2>&1
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --wait

# AMIs built by ami/build-ami.sh (tagged project=agentic-ops) and their snapshots
for ami in $(aws ec2 describe-images --region "$AWS_REGION" --owners self \
               --filters Name=tag:project,Values=agentic-ops --query 'Images[].ImageId' --output text); do
  snaps=$(aws ec2 describe-images --region "$AWS_REGION" --image-ids "$ami" \
            --query 'Images[0].BlockDeviceMappings[].Ebs.SnapshotId' --output text)
  aws ec2 deregister-image --region "$AWS_REGION" --image-id "$ami"
  for s in $snaps; do aws ec2 delete-snapshot --region "$AWS_REGION" --snapshot-id "$s"; done
  echo "deleted $ami ($snaps)"
done
rm -f "$HERE/.ami-id"

aws iam remove-role-from-instance-profile --instance-profile-name agentic-ops-ami-builder --role-name agentic-ops-ami-builder 2>/dev/null
aws iam delete-instance-profile --instance-profile-name agentic-ops-ami-builder 2>/dev/null
aws iam detach-role-policy --role-name agentic-ops-ami-builder --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore 2>/dev/null
aws iam delete-role --role-name agentic-ops-ami-builder 2>/dev/null
aws iam delete-role-policy --role-name "$AGENT_ROLE_NAME" --policy-name bedrock-invoke 2>/dev/null
aws iam delete-role --role-name "$AGENT_ROLE_NAME" 2>/dev/null
echo "standard-mode cleanup done"
