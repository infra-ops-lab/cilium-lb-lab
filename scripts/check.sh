#!/usr/bin/env bash
# Checks every app from OUTSIDE the cluster (a client container on the kind network).
# Usage: scripts/check.sh [label]     -> prints a table and saves it to results/check-<label>.txt
# Set CLUSTER=<kind cluster name> if yours is not "cilium-lb".
set -uo pipefail
label=${1:-now}; out="results/check-$label.txt"; mkdir -p results
docker inspect lb-client >/dev/null 2>&1 || docker run -d --name lb-client --network kind nicolaka/netshoot:v0.13 sleep infinity >/dev/null
client_ip=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' lb-client)
{
echo "# check: $label  $(date '+%F %T')   client IP: $client_ip"
printf "%-8s %-11s %-17s %-6s %-8s %-22s %s\n" NS SERVICE EXTERNAL-IP PORT RESULT POD "CLIENT-IP-SEEN"
kubectl get svc -A --field-selector spec.type=LoadBalancer \
  -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.status.loadBalancer.ingress[0].ip} {.spec.ports[0].port}{"\n"}{end}' |
while read -r ns name ip port; do
  if [[ -z "$ip" ]]; then printf "%-8s %-11s %-17s %-6s %-8s\n" "$ns" "$name" "<pending>" "$port" "NO-IP"; continue; fi
  body=$(docker exec lb-client curl -s -m3 "http://$ip:$port/" 2>/dev/null)
  pod=$(sed -n 's/^Hostname: //p' <<<"$body"); seen=$(sed -n 's/^RemoteAddr: //p' <<<"$body" | cut -d: -f1)
  res=$([[ -n "$pod" ]] && echo OK || echo FAIL)
  printf "%-8s %-11s %-17s %-6s %-8s %-22s %s\n" "$ns" "$name" "$ip" "$port" "$res" "${pod:--}" "${seen:--}"
done
echo
echo "# who answers ARP for each VIP (MAC -> node)"
docker exec lb-client ip neigh flush all >/dev/null 2>&1
kubectl get svc -A --field-selector spec.type=LoadBalancer -o jsonpath='{range .items[*]}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' | sort -u |
while read -r ip; do [[ -z "$ip" ]] && continue
  docker exec lb-client arping -c1 -w2 "$ip" 2>/dev/null | grep -oiE '\[[0-9a-f:]{17}\]' | head -1 | tr -d '[]' | tr 'A-F' 'a-f' | while read -r mac; do
    node=$(for n in $(kind get nodes --name "${CLUSTER:-cilium-lb}"); do [[ "$(docker exec "$n" cat /sys/class/net/eth0/address)" == "$mac" ]] && echo "$n"; done)
    echo "$ip -> $mac ${node:-?}"; done
done
true
} | tee "$out"
