#!/usr/bin/env bash
# Shared settings. Source it: `source scripts/env.sh`. Override any value by exporting it first.
export CLUSTER_NAME="${CLUSTER_NAME:-agentic-ops}"
# DEMO_REGION (not AWS_REGION) so a region already exported in your shell does not silently win.
# Must match metadata.region in infra/cluster.yaml.
export AWS_REGION="${DEMO_REGION:-ap-northeast-2}"
export BEDROCK_MODEL_ID="${BEDROCK_MODEL_ID:-global.anthropic.claude-sonnet-5-5}"
export AUTONOMY="${AUTONOMY:-auto}"          # auto = L3 (auto remediate), suggest = L1 (recommend only)
export ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"
export REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
export AGENT_ROLE_NAME="${CLUSTER_NAME}-ops-agent-bedrock"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
# Image tags written by 02-build-push.sh
[ -f "$ROOT_DIR/.build.env" ] && source "$ROOT_DIR/.build.env"

# Render ${VAR} placeholders in a manifest from the environment (no envsubst needed on macOS).
# Prints nothing unless every placeholder is set, so a partial manifest never reaches kubectl.
render() {
  local out
  out=$(perl -pe 's/\$\{(\w+)\}/exists $ENV{$1} ? $ENV{$1} : die "unset variable: $1\n"/ge' "$1") || return 1
  printf '%s\n' "$out"
}
