#!/usr/bin/env bash
# Standard mode, step 1: create the cluster from infra/standard/cluster.yaml.
#
# By default eksctl creates a new VPC with a NAT gateway, which needs one Elastic IP.
# If your Region is at its Elastic IP quota (default 5), reuse the VPC of an existing eksctl cluster:
#   REUSE_VPC_OF_CLUSTER=agentic-ops ./infra/standard/create-cluster.sh
set -euo pipefail
source "$(dirname "$0")/../../scripts/env.sh"
HERE="$(cd "$(dirname "$0")" && pwd)"
CFG="$HERE/cluster.yaml"

if [ -n "${REUSE_VPC_OF_CLUSTER:-}" ]; then
  VPC_ID=$(aws eks describe-cluster --name "$REUSE_VPC_OF_CLUSTER" --region "$AWS_REGION" \
    --query 'cluster.resourcesVpcConfig.vpcId' --output text)
  echo "reusing VPC $VPC_ID of cluster $REUSE_VPC_OF_CLUSTER"
  CFG=$(mktemp -t std-cluster).yaml
  python3 -I - "$HERE/cluster.yaml" "$VPC_ID" "$AWS_REGION" "$REUSE_VPC_OF_CLUSTER" > "$CFG" <<'PY'
import json, subprocess, sys
src, vpc, region, owner = sys.argv[1:]
subnets = json.loads(subprocess.check_output([
    "aws", "ec2", "describe-subnets", "--region", region, "--filters", f"Name=vpc-id,Values={vpc}",
    f"Name=tag:alpha.eksctl.io/cluster-name,Values={owner}",
    "--query", "Subnets[].{id:SubnetId,az:AvailabilityZone,tags:Tags}", "--output", "json"]))
groups = {"private": {}, "public": {}}
for s in subnets:
    tags = {t["Key"]: t["Value"] for t in s["tags"] or []}
    kind = "public" if tags.get("kubernetes.io/role/elb") == "1" else "private"
    groups[kind][s["az"]] = s["id"]
out_text = open(src).read()
vpc_block = [f"vpc:", f"  id: {vpc}", "  subnets:"]
for kind in ("private", "public"):
    vpc_block.append(f"    {kind}:")
    for az, sid in sorted(groups[kind].items()):
        vpc_block += [f"      {az}:", f"        id: {sid}"]
# insert the vpc block right before 'addons:'
print(out_text.replace("addons:", "\n".join(vpc_block) + "\naddons:", 1), end="")
PY
  echo "--- generated config: $CFG"; sed -n '/^vpc:/,/^addons:/p' "$CFG"
fi
eksctl create cluster -f "$CFG" ${EKSCTL_ARGS:-}
