#!/usr/bin/env bash
# Auto Mode -> Standard, the "prepared" way:
#   A. record the Auto Mode state       B. add Standard add-ons + a managed node group
#   C. drain the Auto Mode nodes        D. disable Auto Mode       E. inspect what is left
# Run each step with: ./10-auto-to-standard.sh <A|B|C|D|E>
set -euo pipefail
C=agentic-ops-switch R=ap-northeast-2 NS=switch-test
HERE="$(cd "$(dirname "$0")" && pwd)"
ts() { date -u +%H:%M:%S; }
case "${1:?step A|B|C|D|E}" in
A)
  aws eks describe-cluster --name $C --region $R --query 'cluster.{compute:computeConfig,storage:storageConfig,lb:kubernetesNetworkConfig.elasticLoadBalancing}' --output json | tee "$HERE/.auto-mode-config.json"
  echo "addons: $(aws eks list-addons --cluster-name $C --region $R --query addons --output text)"
  kubectl get runtimeclass,nodepools,nodeclasses 2>&1
  kubectl -n $NS get svc,pvc -o wide
  kubectl get pv -o custom-columns='PV:.metadata.name,DRIVER:.spec.csi.driver,VOLUME:.spec.csi.volumeHandle'
  ;;
B)
  echo "$(ts) add-ons the managed nodes need (Auto Mode nodes carry their own)"
  for a in vpc-cni kube-proxy eks-pod-identity-agent; do
    aws eks create-addon --cluster-name $C --region $R --addon-name $a >/dev/null && echo "  created $a"
  done
  for a in vpc-cni kube-proxy eks-pod-identity-agent; do aws eks wait addon-active --cluster-name $C --region $R --addon-name $a; done
  echo "$(ts) managed node group std-nodes (2 x m6i.large)"
  eksctl create nodegroup -f "$HERE/nodegroup.yaml"
  echo "$(ts) CoreDNS as an add-on (Auto Mode nodes answer DNS themselves; managed nodes need CoreDNS pods)"
  aws eks create-addon --cluster-name $C --region $R --addon-name coredns >/dev/null
  aws eks wait addon-active --cluster-name $C --region $R --addon-name coredns
  kubectl -n kube-system get deploy/coredns svc/kube-dns 2>&1 | head -5
  echo "$(ts) step B done"
  ;;
C)
  echo "$(ts) cordon + drain the Auto Mode nodes (PDB is respected)"
  AUTO_NODES=$(kubectl get nodes -l eks.amazonaws.com/compute-type=auto -o name)
  kubectl cordon $AUTO_NODES
  kubectl drain $AUTO_NODES --ignore-daemonsets --delete-emptydir-data --timeout=300s || echo "$(ts) drain did not finish (see pods below)"
  kubectl -n $NS get pods -o wide
  echo "$(ts) step C done"
  ;;
D)
  echo "$(ts) DISABLE Auto Mode (compute + storage + load balancing in one request)"
  aws eks update-cluster-config --name $C --region $R \
    --compute-config enabled=false \
    --kubernetes-network-config '{"elasticLoadBalancing":{"enabled": false}}' \
    --storage-config '{"blockStorage":{"enabled": false}}' --query 'update.id' --output text | tee "$HERE/.disable-update-id"
  until [ "$(aws eks describe-update --name $C --region $R --update-id "$(cat "$HERE/.disable-update-id")" --query update.status --output text)" != "InProgress" ]; do sleep 15; done
  echo "$(ts) update finished: $(aws eks describe-update --name $C --region $R --update-id "$(cat "$HERE/.disable-update-id")" --query update.status --output text)"
  ;;
E)
  aws eks describe-cluster --name $C --region $R --query 'cluster.computeConfig' --output json
  kubectl get nodes -L eks.amazonaws.com/compute-type
  kubectl get runtimeclass,nodepools 2>&1
  kubectl -n $NS get pods -o wide; kubectl -n $NS get svc
  VOL=$(kubectl get pv -o jsonpath='{.items[0].spec.csi.volumeHandle}')
  echo "EBS volume $VOL: $(aws ec2 describe-volumes --region $R --volume-ids "$VOL" --query 'Volumes[0].State' --output text 2>&1)"
  echo "in-cluster DNS from a managed node:"
  kubectl -n $NS run dnscheck --rm -i --restart=Never --image=public.ecr.aws/docker/library/busybox:1.37 \
    --overrides='{"spec":{"nodeSelector":{"eks.amazonaws.com/nodegroup":"std-nodes"}}}' -- nslookup web-auto-nlb.switch-test.svc.cluster.local 2>&1 | tail -4
  ;;
esac
