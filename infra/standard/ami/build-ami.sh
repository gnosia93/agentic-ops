#!/usr/bin/env bash
# Build a Nitro Sandbox-capable EKS node AMI (for Standard mode, i.e. non-Auto Mode node groups).
#   1. launch a builder from the EKS-optimized AL2023 AMI, with Nitro Enclaves enabled
#   2. run install-nitro-sandbox.sh on it through SSM (no SSH, no inbound ports)
#   3. reboot and verify: new kernel, mempool boot arg, /dev/nitro_enclaves, cri-proxy enabled
#   4. clean up, create the AMI, terminate the builder
# Output: the AMI ID in infra/standard/.ami-id
set -euo pipefail
source "$(dirname "$0")/../../../scripts/env.sh"
K8S_MINOR="${K8S_MINOR:-1.36}"
BUILDER_TYPE="${BUILDER_TYPE:-m6i.xlarge}"     # must support Nitro Sandboxes (not *.large, not flex)
ROLE=agentic-ops-ami-builder
HERE="$(cd "$(dirname "$0")" && pwd)"

echo "== base AMI and the matching Nitro Sandbox bundle"
BASE_AMI=$(aws ssm get-parameter --region "$AWS_REGION" --query Parameter.Value --output text \
  --name "/aws/service/eks/optimized-ami/${K8S_MINOR}/amazon-linux-2023/x86_64/standard/recommended/image_id")
read -r AMI_NAME AMI_DESC <<<"$(aws ec2 describe-images --region "$AWS_REGION" --image-ids "$BASE_AMI" \
  --query 'Images[0].[Name,Description]' --output text | tr '\t' ' ')"
K8S_VERSION=$(grep -oE 'k8s: [0-9.]+' <<<"$AMI_DESC" | awk '{print $2}')
D=$(grep -oE 'v[0-9]{8}$' <<<"$AMI_NAME" | tr -d v); BUNDLE_DATE="${D:0:4}-${D:4:2}-${D:6:2}"
echo "base=$BASE_AMI ($AMI_NAME) k8s=$K8S_VERSION bundle=$BUNDLE_DATE"
aws s3 ls --no-sign-request --region us-west-2 \
  "s3://amazon-eks/${K8S_VERSION}/${BUNDLE_DATE}/nitro-sandboxes-runtime/linux/amd64/" >/dev/null ||
  { echo "no Nitro Sandbox bundle for ${K8S_VERSION}/${BUNDLE_DATE}" >&2; exit 1; }

echo "== builder IAM role (SSM only)"
if ! aws iam get-role --role-name "$ROLE" >/dev/null 2>&1; then
  aws iam create-role --role-name "$ROLE" --assume-role-policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  aws iam create-instance-profile --instance-profile-name "$ROLE" >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name "$ROLE" --role-name "$ROLE"
  sleep 15   # instance profile propagation
fi

echo "== launch builder ($BUILDER_TYPE, Nitro Enclaves enabled)"
# Needs a subnet with an internet route (dnf, GitHub, S3) and public IPs. Default: a public subnet
# of an eksctl-created VPC from this demo (tag kubernetes.io/role/elb=1). Override with BUILDER_SUBNET_ID.
SUBNET="${BUILDER_SUBNET_ID:-$(aws ec2 describe-subnets --region "$AWS_REGION" \
  --filters Name=tag:kubernetes.io/role/elb,Values=1 \
            "Name=tag:alpha.eksctl.io/cluster-name,Values=agentic-ops-std,agentic-ops" \
  --query 'Subnets[0].SubnetId' --output text)}"
[ "$SUBNET" != "None" ] && [ -n "$SUBNET" ] || { echo "no public subnet found; set BUILDER_SUBNET_ID" >&2; exit 1; }
echo "subnet=$SUBNET"
IID=$(aws ec2 run-instances --region "$AWS_REGION" --image-id "$BASE_AMI" --instance-type "$BUILDER_TYPE" \
  --subnet-id "$SUBNET" --associate-public-ip-address --iam-instance-profile "Name=$ROLE" \
  --enclave-options Enabled=true --metadata-options HttpTokens=required,HttpPutResponseHopLimit=2 \
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=40,VolumeType=gp3,DeleteOnTermination=true}' \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=agentic-ops-ami-builder},{Key=project,Value=agentic-ops}]" \
  --query 'Instances[0].InstanceId' --output text)
echo "builder=$IID"
trap 'echo "!! failed - terminating builder $IID"; aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$IID" >/dev/null' ERR

wait_ssm() {
  for _ in $(seq 1 60); do
    [ "$(aws ssm describe-instance-information --region "$AWS_REGION" --filters "Key=InstanceIds,Values=$IID" \
      --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null)" = "Online" ] && return 0
    sleep 10
  done
  echo "SSM agent never came online" >&2; return 1
}
run_ssm() {  # run_ssm <description> <shell commands...>; prints output, fails on non-zero exit
  local desc="$1"; shift
  local params; params=$(python3 -I -c 'import json,sys;print(json.dumps({"commands":sys.argv[1:],"executionTimeout":["3600"]}))' "$@")
  local cid; cid=$(aws ssm send-command --region "$AWS_REGION" --instance-ids "$IID" --document-name AWS-RunShellScript \
    --comment "$desc" --parameters "$params" --query Command.CommandId --output text)
  local st
  while :; do
    st=$(aws ssm get-command-invocation --region "$AWS_REGION" --command-id "$cid" --instance-id "$IID" \
      --query Status --output text 2>/dev/null || echo Pending)
    case "$st" in Pending|InProgress|Delayed) sleep 10 ;; *) break ;; esac
  done
  aws ssm get-command-invocation --region "$AWS_REGION" --command-id "$cid" --instance-id "$IID" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text | tail -40
  [ "$st" = "Success" ] || { echo "SSM step '$desc' ended with $st" >&2; return 1; }
}

aws ec2 wait instance-running --region "$AWS_REGION" --instance-ids "$IID"
wait_ssm

echo "== install the Nitro Sandbox runtime"
SCRIPT_B64=$(base64 < "$HERE/install-nitro-sandbox.sh" | tr -d '\n')
run_ssm "install nitro sandbox" \
  "echo $SCRIPT_B64 | base64 -d > /tmp/install.sh" \
  "KUBERNETES_VERSION=$K8S_VERSION BUNDLE_DATE=$BUNDLE_DATE bash /tmp/install.sh"

echo "== reboot and verify"
aws ec2 reboot-instances --region "$AWS_REGION" --instance-ids "$IID"
sleep 60; wait_ssm
run_ssm "verify" \
  'set -e; echo "kernel: $(uname -r)"; grep -o "nitro_enclaves.mempool=[^ ]*" /proc/cmdline' \
  'test -e /dev/nitro_enclaves && echo "/dev/nitro_enclaves present"' \
  'echo "cri-proxy: $(systemctl is-enabled cri-proxy)"; firecracker --version | head -1' \
  'ls -la /var/lib/nitro-sandbox-images/'

echo "== clean up and create the AMI"
run_ssm "cleanup" \
  'dnf clean all; rm -rf /var/cache/dnf /tmp/install.sh' \
  'rm -rf /etc/hostname /etc/machine-id /etc/ssh/ssh_host* /home/ec2-user/.ssh/authorized_keys /root/.ssh/authorized_keys /var/lib/cloud/data /var/lib/cloud/instance /var/lib/cloud/instances /var/lib/cloud/sem /var/log/cloud-init*.log /var/log/messages' \
  'touch /etc/machine-id; sync'
aws ec2 stop-instances --region "$AWS_REGION" --instance-ids "$IID" >/dev/null
aws ec2 wait instance-stopped --region "$AWS_REGION" --instance-ids "$IID"
AMI_ID=$(aws ec2 create-image --region "$AWS_REGION" --instance-id "$IID" \
  --name "agentic-ops-eks-al2023-nitro-sandbox-${K8S_VERSION}-$(date +%Y%m%d%H%M)" \
  --description "EKS AL2023 ${K8S_VERSION} + Nitro Sandbox runtime (bundle ${BUNDLE_DATE}) from ${BASE_AMI}" \
  --tag-specifications "ResourceType=image,Tags=[{Key=project,Value=agentic-ops},{Key=nitro-sandbox-bundle,Value=${K8S_VERSION}/${BUNDLE_DATE}}]" \
  --query ImageId --output text)
echo "ami=$AMI_ID (waiting until available...)"
aws ec2 wait image-available --region "$AWS_REGION" --image-ids "$AMI_ID"
trap - ERR
aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$IID" >/dev/null
echo "$AMI_ID" > "$HERE/../.ami-id"
echo "DONE: $AMI_ID saved to infra/standard/.ami-id"
