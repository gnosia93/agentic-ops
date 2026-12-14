#!/usr/bin/env bash
# Step 6: follow what the agent does (audit log + final incident report).
set -euo pipefail
kubectl -n shop get pods
echo "---- ops-agent logs (Ctrl-C to stop)"
kubectl -n agentic-ops logs deploy/ops-agent -f --tail=50
