#!/usr/bin/env bash
# Standard -> Auto Mode (re-enable), then move the workloads back onto Auto Mode nodes.
#   F. enable Auto Mode (same node role and node pools as before)   G. inspect
#   H. drain the managed node group onto Auto Mode nodes            I. delete the managed node group
set -euo pipefail
C=agentic-ops-switch R=ap-northeast-2 NS=switch-test
HERE="$(cd "$(dirname "$0")" && pwd)"
ts() { date -u +%H:%M:%S; }
case "${1:?step F|G|H|I}" in
F)
  ROLE=$(python3 -I -c "import json;print(json.load(open('$HERE/.auto-mode-config.json'))['compute']['nodeRoleArn'])")
  echo "$(ts) ENABLE Auto Mode (node role $ROLE)"
  aws eks update-cluster-config --name $C --region $R \
    --compute-config "{\"enabled\":true,\"nodeRoleArn\":\"$ROLE\",\"nodePools\":[\"general-purpose\",\"system\"]}" \
    --kubernetes-network-config '{"elasticLoadBalancing":{"enabled": true}}' \
    --storage-config '{"blockStorage":{"enabled": true}}' --query 'update.id' --output text | tee "$HERE/.enable-update-id"
  until [ "$(aws eks describe-update --name $C --region $R --update-id "$(cat "$HERE/.enable-update-id")" --query update.status --output text)" != "InProgress" ]; do sleep 15; done
  echo "$(ts) update finished: $(aws eks describe-update --name $C --region $R --update-id "$(cat "$HERE/.enable-update-id")" --query update.status --output text)"
  ;;
G)
  kubectl get runtimeclass,nodepools 2>&1
  kubectl get nodes -L eks.amazonaws.com/compute-type
  kubectl -n $NS get pods -o wide; kubectl -n $NS get svc
  ;;
H)
  echo "$(ts) cordon + drain std-nodes so pods move to Auto Mode nodes"
  STD=$(kubectl get nodes -l eks.amazonaws.com/nodegroup=std-nodes -o name)
  kubectl cordon $STD
  kubectl drain $STD --ignore-daemonsets --delete-emptydir-data --timeout=600s || echo "$(ts) drain did not finish"
  kubectl -n $NS get pods -o wide
  echo "$(ts) step H done"
  ;;
I)
  eksctl delete nodegroup --cluster $C --region $R --name std-nodes --wait
  ;;
esac
