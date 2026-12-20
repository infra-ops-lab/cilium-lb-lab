# Practice: Cilium as your LoadBalancer

**Goal:** expose `shop` and `api` with `type: LoadBalancer` using only Cilium. `shop` gets any IP from the pool, `api` gets exactly `172.18.250.210`, and both answer a curl from `lb-client` (a container on the kind network that plays "a laptop on the LAN").

**Start state:** do step 1 of the [README](README.md#1-cluster-with-cilium-as-the-cni-no-kube-proxy) only (cluster, Cilium as CNI, apps). Write your own files in `my/`. Try each task first, then open the hint, then the answer.

```bash
mkdir -p my
docker run -d --name lb-client --network kind nicolaka/netshoot:v0.13 sleep infinity
```

---

## Task 0. Look around

```bash
kubectl get nodes
kubectl get pods -n shop -o wide
kubectl get pods -n api -o wide
```

**Check:** 4 nodes Ready? 2 pods each? Which nodes are they on?

## Task 1. See the problem

Write `my/shop-svc.yaml`: a Service in namespace `shop`, type `LoadBalancer`, port 80, pods labelled `app: shop`. Apply it and run `kubectl get svc -n shop`.

**Question:** what does `EXTERNAL-IP` show, and why?

<details><summary>Hint</summary>

`kubectl explain service.spec` and `kubectl get pods -n shop --show-labels`.
</details>

<details><summary>Answer</summary>

```yaml
apiVersion: v1
kind: Service
metadata:
  name: shop
  namespace: shop
spec:
  type: LoadBalancer
  selector:
    app: shop
  ports:
  - port: 80
    targetPort: 80
```

`<pending>`: no cloud provider and no IP pool, so nobody assigns an IP.
</details>

## Task 2. Turn on L2 announcements

```bash
cilium config view | grep -E "l2-announcements|kube-proxy-replacement "
```

Copy `cilium/values-cni.yaml` to `my/values.yaml`, enable L2 announcements, raise the API client rate limit, then `helm upgrade` and restart the agents.

**Question:** why does L2 need a higher API rate limit?

<details><summary>Hint</summary>

Look for `l2announcements.enabled` and `k8sClientRateLimit` on the [L2 Announcements docs page](https://docs.cilium.io/en/v1.20/network/l2-announcements/).
</details>

<details><summary>Answer</summary>

```bash
cp cilium/values-cni.yaml my/values.yaml
cat >> my/values.yaml <<'EOF'
l2announcements:
  enabled: true
k8sClientRateLimit:
  qps: 20
  burst: 40
EOF
helm upgrade cilium cilium/cilium --version 1.20.6 -n kube-system -f my/values.yaml
kubectl -n kube-system rollout restart ds/cilium deploy/cilium-operator
kubectl -n kube-system rollout status ds/cilium
```

Each announced IP is a Lease that the holder node keeps renewing through the API server. More IPs means more API calls, and the default limit can be too low.
</details>

## Task 3. Create an IP pool

Write `my/pool.yaml` (kind `CiliumLoadBalancerIPPool`) for `172.18.250.200` to `172.18.250.220`. Apply it, then:

```bash
kubectl get ippools
kubectl get svc -n shop
docker exec lb-client curl -s -m3 http://<EXTERNAL-IP>/ ; echo "exit=$?"
```

**Question:** the Service got an IP. Did curl work? Why or why not?

<details><summary>Hint</summary>

`kubectl explain ciliumloadbalancerippool.spec.blocks`. The pool is cluster-scoped (no namespace).
</details>

<details><summary>Answer</summary>

```yaml
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: lan-pool
spec:
  blocks:
  - start: "172.18.250.200"
    stop: "172.18.250.220"
```

The IP appears, but curl times out (exit 28). The pool only assigns the IP. No node answers ARP for it yet.
</details>

## Task 4. Announce the IPs

Write `my/l2.yaml` (kind `CiliumL2AnnouncementPolicy`) that announces LoadBalancer IPs on `eth0`. Apply it and curl again.

**Question:** does curl work now? What do `Hostname` and `RemoteAddr` tell you?

<details><summary>Hint</summary>

Fields: `interfaces` (list of regexes) and `loadBalancerIPs: true`. apiVersion `cilium.io/v2alpha1`.
</details>

<details><summary>Answer</summary>

```yaml
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: lan
spec:
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
```

curl returns `Name: shop`. `Hostname` is the pod that answered. `RemoteAddr` is a cluster-internal IP, not the client's, because `externalTrafficPolicy: Cluster` hides the client IP.
</details>

## Task 5. Find who is answering

```bash
kubectl -n kube-system get lease | grep l2announce
docker exec lb-client arping -c1 <EXTERNAL-IP>
for n in $(kind get nodes --name cilium-lb); do echo "$n $(docker exec $n cat /sys/class/net/eth0/address)"; done
```

**Question:** which node holds the lease? Does its MAC match the arping reply?

<details><summary>Answer</summary>

The lease names one node (HOLDER), and the arping MAC is that node's `eth0` MAC. One node answers per IP. Cilium then load-balances to pods on any node.
</details>

## Task 6. A fixed IP for api

Write `my/api-svc.yaml` so `api` always gets `172.18.250.210`.

**Question:** which annotation did you use?

<details><summary>Hint</summary>

[LB IPAM docs](https://docs.cilium.io/en/v1.20/network/lb-ipam/), "Requesting IPs". It starts with `lbipam.cilium.io/`.
</details>

<details><summary>Answer</summary>

```yaml
apiVersion: v1
kind: Service
metadata:
  name: api
  namespace: api
  annotations:
    lbipam.cilium.io/ips: "172.18.250.210"
spec:
  type: LoadBalancer
  selector:
    app: api
  ports:
  - port: 80
    targetPort: 80
```

MetalLB's `metallb.io/loadBalancerIPs` is a MetalLB annotation. Use Cilium's when Cilium does LB IPAM.
</details>

## Task 7. Failover

```bash
docker stop <holder-node>
time (until docker exec lb-client curl -s -m1 http://172.18.250.200/ | grep -q Hostname; do sleep 0.5; done)
kubectl -n kube-system get lease | grep l2announce
docker start <holder-node>
```

**Question:** how long did it take? Why would a crash be slower than a clean stop?

<details><summary>Answer</summary>

On a clean stop, Cilium gives up the lease at shutdown, so another node takes over almost at once. In a crash nobody gives it up, so the others wait until it expires (`l2announcements.leaseDuration`, 15s default).

**kind trap:** don't time crash failover with `docker kill` plus curl. The Docker bridge floods frames for the dead MAC to all nodes and another Cilium agent answers, which looks unrealistically fast. Watch the lease HOLDER change instead.
</details>

## Task 8. Explain it back

In 4 lines: what do the Helm flag, the IP pool and the L2 policy each do? When would you still pick MetalLB?

<details><summary>Answer</summary>

Helm flag: lets Cilium answer ARP. Pool: decides which IP a Service gets. L2 policy: decides which IPs get announced, and on which interface. Pick MetalLB when Cilium isn't your CNI, when Cilium runs without kube-proxy replacement, or when you need L2 that isn't marked beta.
</details>
