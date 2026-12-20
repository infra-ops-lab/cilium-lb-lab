# Cilium as your LoadBalancer on bare metal (no MetalLB)

On bare metal, a `type: LoadBalancer` Service waits forever at `<pending>`: no cloud provider hands out an IP. MetalLB has long been the standard fix. **If Cilium is already your CNI, it can do the same job.** One tool less.

![From MetalLB to Cilium on bare metal](docs/metallb-to-cilium.png)

Tested on **kind v0.33 · Kubernetes 1.36.1 · Cilium 1.20.6 (kube-proxy replacement) · MetalLB 0.16.2** (panel 1, for comparison). Panel 3 (BGP) follows the Cilium docs and is not part of this lab yet.

- [What you need](#what-you-need-3-pieces)
- [Run the lab](#run-the-lab)
- [What I saw](#what-i-saw)
- [MetalLB or Cilium?](#metallb-or-cilium)
- [Practice it yourself (8 tasks)](PRACTICE.md)

## What you need: 3 pieces

| Piece | Job | MetalLB equivalent |
|---|---|---|
| Helm: `l2announcements.enabled: true` | Lets Cilium answer ARP for LoadBalancer IPs | speaker |
| [`CiliumLoadBalancerIPPool`](manifests/pool.yaml) | Which IPs Services may get | `IPAddressPool` |
| [`CiliumL2AnnouncementPolicy`](manifests/l2-policy.yaml) | Which IPs get announced, on which interface | `L2Advertisement` |

## Run the lab

You need Docker, `kind`, `kubectl` and `helm`. The [`cilium` CLI](https://github.com/cilium/cilium-cli) is optional (used for `cilium status`).

### 1. Cluster with Cilium as the CNI (no kube-proxy)

```bash
git clone https://github.com/infra-ops-lab/cilium-lb-lab && cd cilium-lb-lab
kind create cluster --config kind.yaml --image kindest/node:v1.36.1
helm repo add cilium https://helm.cilium.io && helm repo update cilium
helm install cilium cilium/cilium --version 1.20.6 -n kube-system -f cilium/values-cni.yaml
kubectl -n kube-system rollout status ds/cilium
kubectl apply -f manifests/apps.yaml
```

### 2. Create the Services: they stay pending

```bash
kubectl apply -f manifests/services.yaml
kubectl get svc -A --field-selector spec.type=LoadBalancer
```

```
NAMESPACE   NAME   TYPE           CLUSTER-IP      EXTERNAL-IP
api         api    LoadBalancer   10.96.227.215   <pending>
shop        shop   LoadBalancer   10.96.142.58    <pending>
```

### 3. Turn on L2 announcements

[`cilium/values-lb.yaml`](cilium/values-lb.yaml) adds `l2announcements.enabled: true` and a higher `k8sClientRateLimit`, because every announced IP is a Lease that the holder node keeps renewing through the API server.

```bash
helm upgrade cilium cilium/cilium --version 1.20.6 -n kube-system -f cilium/values-lb.yaml
kubectl -n kube-system rollout restart ds/cilium deploy/cilium-operator
kubectl -n kube-system rollout status ds/cilium
```

### 4. Add the IP pool

```bash
kubectl apply -f manifests/pool.yaml
kubectl get svc -A --field-selector spec.type=LoadBalancer
```

```
NAMESPACE   NAME   TYPE           EXTERNAL-IP
api         api    LoadBalancer   172.18.250.210     <- asked for with lbipam.cilium.io/ips
shop        shop   LoadBalancer   172.18.250.200     <- next free IP
```

Test from a container on the kind network (it plays "a laptop on the same LAN"):

```bash
docker run -d --name lb-client --network kind nicolaka/netshoot:v0.13 sleep infinity
docker exec lb-client curl -m3 http://172.18.250.200/
# curl: (28) Connection timed out
```

> **The gotcha:** the pool only *assigns* the IP. No node answers ARP for it yet, so nothing on the network can reach it.

### 5. Announce the IPs

```bash
kubectl apply -f manifests/l2-policy.yaml
docker exec lb-client curl -s http://172.18.250.200/
```

```
Name: shop
Hostname: shop-5464746479-c5zct
RemoteAddr: 10.244.3.172:42324
```

### 6. Who is answering?

```bash
kubectl -n kube-system get lease | grep l2announce
docker exec lb-client arping -c1 172.18.250.200
for n in $(kind get nodes --name cilium-lb); do echo "$n $(docker exec $n cat /sys/class/net/eth0/address)"; done
# or all of it at once:
scripts/check.sh
```

```
cilium-l2announce-api.api     cilium-lb-worker2
cilium-l2announce-shop.shop   cilium-lb-worker2
Unicast reply from 172.18.250.200 [42:EC:53:00:3E:0D]     <- worker2's eth0
```

### 7. Failover

```bash
docker stop cilium-lb-worker2       # the lease holder
time (until docker exec lb-client curl -s -m1 http://172.18.250.200/ | grep -q Hostname; do sleep 0.5; done)
kubectl -n kube-system get lease | grep l2announce
docker start cilium-lb-worker2
```

### Clean up

```bash
docker rm -f lb-client
kind delete cluster --name cilium-lb
```

## What I saw

| Test | Result |
|---|---|
| Service, no LB config | `<pending>` |
| Pool only | IP assigned, **curl timed out** |
| Pool + L2 policy | Reachable. One node (the lease holder) answers ARP for each IP |
| Fixed IP with `lbipam.cilium.io/ips` | Got exactly `172.18.250.210` |
| Source IP seen by the pod (`externalTrafficPolicy: Cluster`) | `10.244.3.172` (cluster-internal), not the client's `172.18.0.15` |
| Clean node stop (`docker stop`) | Lease handed over, traffic back in ~0.5s |
| Node crash (`docker kill`) | Lease moved to a live node ~15–20s later (`l2announcements.leaseDuration` defaults to 15s) |

> **kind caveat:** after a `docker kill`, traffic kept flowing before the lease moved, because the Docker bridge floods frames for the dead node's MAC to every node and another Cilium agent answered. A real switch won't do that reliably, so watch the lease holder, not curl, when you test crash failover on kind.

Good to know:

- **One node answers per IP** in L2 mode, so all traffic for that IP enters through one node. That's failover, not load-balancing across nodes. For that, look at Cilium's BGP mode.
- **L2 announcements need kube-proxy replacement**, and they are still marked **beta** in the Cilium docs.
- Use **free IPs from your LAN** for the pool. They must not overlap the pod CIDR, the Service CIDR or your DHCP range.

## MetalLB or Cilium?

- **Cilium is already your CNI** (with kube-proxy replacement) → use Cilium
- **Another CNI** (Calico, Flannel…) → keep MetalLB; don't change your CNI for this
- **Need L2 that isn't marked beta** → MetalLB
- **BGP routers available** → Cilium BGP mode spreads traffic over several nodes

Simple rule: **don't add a tool for a job your CNI already does.**

For comparison, the MetalLB version of the same setup is in [`metallb/pool.yaml`](metallb/pool.yaml).

## Files

```
kind.yaml               4-node kind cluster, no default CNI, no kube-proxy
cilium/values-cni.yaml  Cilium as CNI + kube-proxy replacement
cilium/values-lb.yaml   + L2 announcements and API rate limit
manifests/apps.yaml     two whoami apps: shop, api
manifests/services.yaml LoadBalancer Services (api asks for a fixed IP)
manifests/pool.yaml     CiliumLoadBalancerIPPool 172.18.250.200-220
manifests/l2-policy.yaml CiliumL2AnnouncementPolicy on eth0
metallb/pool.yaml       the MetalLB way, for comparison
scripts/check.sh        curl every LoadBalancer IP + show which node answers ARP
PRACTICE.md             8 hands-on tasks with hints and answers
```

## Docs

- [Cilium LB IPAM](https://docs.cilium.io/en/v1.20/network/lb-ipam/)
- [Cilium L2 Announcements](https://docs.cilium.io/en/v1.20/network/l2-announcements/)
- [Cilium BGP Control Plane](https://docs.cilium.io/en/v1.20/network/bgp-control-plane/bgp-control-plane/)
