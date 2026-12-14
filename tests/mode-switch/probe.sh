#!/usr/bin/env bash
# External availability probe: one HTTP GET per second to each LoadBalancer Service.
# Re-reads the LB hostname every 15s, so a recreated LB (new DNS name) is picked up.
# Output lines: <utc time> <service> <http code | 000=fail> <hostname>
# Usage: KUBECONFIG=... ./probe.sh > probe.log
NS=switch-test; SVCS="web-auto-nlb web-default-lb"
i=0
while true; do
  if [ $((i % 15)) -eq 0 ]; then
    for s in $SVCS; do
      h=$(kubectl -n $NS get svc "$s" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
      eval "HOST_${s//-/_}=\"${h:-none}\""
    done
  fi
  for s in $SVCS; do
    eval "h=\$HOST_${s//-/_}"
    if [ "$h" = "none" ]; then code=nolb; else
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://$h/" 2>/dev/null || true); fi
    echo "$(date -u +%H:%M:%S) $s ${code:-000} $h"
  done
  i=$((i + 1)); sleep 1
done
