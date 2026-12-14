#!/usr/bin/env bash
# Standard mode: add a managed node group that can run Nitro Sandbox pods.
# What makes a node sandbox-capable:
#   - the custom AMI from ami/build-ami.sh (kernel 6.18.51+, mempool boot arg, shim, Firecracker, guest image)
#   - EnclaveOptions.Enabled=true in the launch template (without it the node never advertises sandbox capacity)
#   - a supported instance type (see the EC2 Nitro Sandboxes docs: e.g. m6i.xlarge yes, m6i.large no)
# With a custom AMI the launch template must carry the nodeadm NodeConfig that joins the node to the cluster.
set -euo pipefail
source "$(dirname "$0")/../../scripts/env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-agentic-ops-std}"
NG=sandbox
INSTANCE_TYPE="${SANDBOX_INSTANCE_TYPE:-m6i.xlarge}"
AMI_ID="${AMI_ID:-$(cat "$HERE/.ami-id")}"
LT_NAME="${CLUSTER_NAME}-sandbox"

echo "== cluster details for the node bootstrap config"
q() { aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" --query "$1" --output text; }
ENDPOINT=$(q cluster.endpoint); CA=$(q cluster.certificateAuthority.data)
SVC_CIDR=$(q cluster.kubernetesNetworkConfig.serviceIpv4Cidr)
# Reuse the node role and private subnets of the existing 'system' node group.
ng() { aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name system --region "$AWS_REGION" \
         --query "$1" --output text; }
NODE_ROLE=$(ng nodegroup.nodeRole); SUBNETS=$(ng 'nodegroup.subnets[]')
for v in ENDPOINT CA SVC_CIDR NODE_ROLE SUBNETS; do
  [ -n "${!v}" ] && [ "${!v}" != "None" ] || { echo "could not read $v" >&2; exit 1; }
done
echo "endpoint=$ENDPOINT service_cidr=$SVC_CIDR role=$NODE_ROLE subnets=$SUBNETS"

USER_DATA=$(cat <<EOF | base64 | tr -d '\n'
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="BOUNDARY"

--BOUNDARY
Content-Type: application/node.eks.aws

apiVersion: node.eks.aws/v1alpha1
kind: NodeConfig
spec:
  cluster:
    name: ${CLUSTER_NAME}
    apiServerEndpoint: ${ENDPOINT}
    certificateAuthority: ${CA}
    cidr: ${SVC_CIDR}
--BOUNDARY--
EOF
)

echo "== launch template ${LT_NAME} (AMI ${AMI_ID}, ${INSTANCE_TYPE}, Nitro Enclaves ENABLED)"
LT_DATA=$(python3 -I - "$AMI_ID" "$INSTANCE_TYPE" "$USER_DATA" <<'PY'
import json, sys
ami, itype, ud = sys.argv[1:]
print(json.dumps({
    "ImageId": ami, "InstanceType": itype, "UserData": ud,
    "EnclaveOptions": {"Enabled": True},
    "MetadataOptions": {"HttpTokens": "required", "HttpPutResponseHopLimit": 2},
    "BlockDeviceMappings": [{"DeviceName": "/dev/xvda", "Ebs": {"VolumeSize": 80, "VolumeType": "gp3"}}],
    "TagSpecifications": [{"ResourceType": "instance", "Tags": [{"Key": "project", "Value": "agentic-ops"}]}],
}))
PY
)
if aws ec2 describe-launch-templates --region "$AWS_REGION" --launch-template-names "$LT_NAME" >/dev/null 2>&1; then
  aws ec2 create-launch-template-version --region "$AWS_REGION" --launch-template-name "$LT_NAME" \
    --launch-template-data "$LT_DATA" >/dev/null
else
  aws ec2 create-launch-template --region "$AWS_REGION" --launch-template-name "$LT_NAME" \
    --launch-template-data "$LT_DATA" >/dev/null
fi
LT_VER=$(aws ec2 describe-launch-templates --region "$AWS_REGION" --launch-template-names "$LT_NAME" \
  --query 'LaunchTemplates[0].LatestVersionNumber' --output text)

echo "== managed node group '${NG}'"
aws eks create-nodegroup --region "$AWS_REGION" --cluster-name "$CLUSTER_NAME" --nodegroup-name "$NG" \
  --node-role "$NODE_ROLE" --subnets $SUBNETS \
  --launch-template "name=${LT_NAME},version=${LT_VER}" \
  --scaling-config minSize=1,maxSize=2,desiredSize=1 \
  --labels role=sandbox --tags project=agentic-ops >/dev/null
aws eks wait nodegroup-active --region "$AWS_REGION" --cluster-name "$CLUSTER_NAME" --nodegroup-name "$NG"

echo "== RuntimeClasses (not pre-installed in Standard mode)"
kubectl apply -f "$HERE/runtimeclass.yaml"
echo "== sandbox nodes and their advertised sandbox capacity"
kubectl get nodes -l eks.amazonaws.com/nitro-sandbox=true \
  -o custom-columns='NAME:.metadata.name,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,SANDBOX_SLOTS:.status.allocatable.eks\.amazonaws\.com/nitro-sandbox'
