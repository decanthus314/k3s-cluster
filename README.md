# k3s homelab

Ansible that turns a few small PCs and a NAS into a Kubernetes cluster for
running home services and learning how container orchestration works.

Bring two or more machines running Ubuntu Server 24.04 and a NAS that serves
NFS. You describe them in one file, and the playbooks build:

- a **k3s** cluster: one control-plane server plus workers
- **failover**: when a worker dies, its pods restart on the others within
  about a minute and a half
- **shared storage**: app volumes live on the NAS, so pods keep their data
  when they move between nodes
- **a front door**: one floating IP (MetalLB) in front of Traefik, which
  routes each hostname to its app, so `app.lab.example.com` keeps working
  when the node that held the address dies
- a **demo app** to watch failover happen

The repo is written to be read: every role, template and setting explains
what it does and why.

## What this is, and what it isn't

**It is** a learning lab and a home for self-hosted services:

- one k3s server plus one or more workers, with failover between workers
- persistent storage on a NAS you already have
- readable Ansible that you are meant to open and change
- tested with Ubuntu Server 24.04 on x86_64 mini PCs, k3s v1.37, and a
  consumer NAS serving NFSv3

**It is not:**

- **A highly available control plane.** There is exactly one server. Listing
  more than one host under `k3s_server` is not supported: each would start
  its own separate cluster, and the workers would join only the first. Real
  control-plane HA needs embedded etcd, an odd number of servers and a stable
  API address. See "Ideas for what to learn next".
- **Highly available storage.** The NAS is a single point of failure for
  every app that keeps data.
- **Hardened for production or the internet.** It uses k3s defaults. NFS
  trusts the nodes (no root squash, no Kerberos), there are no network
  policies between apps, and the admin kubeconfig has full control. Keep it on
  a private network or VLAN, and put nothing on the internet without adding
  TLS and authentication first.
- **Backed up for you.** App data on the NAS and the cluster state on the
  server both need your own backups (see [docs/operations.md](docs/operations.md)).
- **For shared machines.** It takes over the nodes' networking, turns off
  swap and removes Docker with its data.
- **Tested elsewhere.** Other distributions (it relies on apt and netplan),
  ARM boards such as Raspberry Pi, and other k3s versions may need changes.

## Quick start

```bash
git clone <this repo> && cd <repo>
ansible-galaxy collection install -r requirements.yml
ssh-keygen -t ed25519 -f ~/.ssh/ansible_key -C ansible
cp inventory.example.yml inventory.yml     # then fill in your machines and NAS
bash run-bootstrap.sh                       # once per fresh Ubuntu node
bash run-site.sh                            # builds the cluster
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes
```

The full walkthrough, including router and NAS preparation, is in
**[docs/setup.md](docs/setup.md)**.

**The nodes should be dedicated to the cluster.** The playbooks switch their
networking to DHCP, turn off swap, and remove Docker along with its images,
containers and volumes.

## How it is laid out

| Part | Role |
|---|---|
| Server (1) | k3s control plane: API server, scheduler, controllers, datastore. Also runs workloads. |
| Workers (1+) | Run your containers. Pods fail over between them. |
| NAS | NFS shares, used for persistent volumes through the NFS CSI driver. |
| Router | Hands each node a fixed address through DHCP reservations, and resolves app names to the floating IP. |

### What survives what

- **A worker dies:** after about 50 seconds it is marked NotReady, and 30
  seconds later its pods are recreated on other nodes. Apps with several
  replicas keep serving throughout.
- **The server dies:** nothing is rescheduled and `kubectl` stops answering
  until it is back. Pods on the workers keep running, but k3s places its own
  CoreDNS (service names) and Traefik (ingress) on any node, often the server,
  so name lookups between services and web traffic through Traefik may stop too.
- **The NAS dies:** every app that stores data stops.

Making those highly available too is a good next project: see the list at the
end. Until then, this is a cluster that rides out a worker failure, not one
without single points of failure.

## Repo map

```
inventory.example.yml    template for your machines and NAS: copy to inventory.yml
site.yml                 builds or updates everything; safe to rerun, never reboots
preflight.yml            sanity checks on the inventory, run before anything else
upgrade.yml              rolling OS upgrade: drain, patch, reboot, uncordon, one node at a time
network.yml              DHCP config with automatic rollback, optional VLAN-move watchdog
bootstrap.yml            first-time setup of a fresh Ubuntu node
roles/
  network/               netplan via DHCP, safe apply with rollback, DHCP watchdog
  common/                packages, swap off, kernel settings for container networking
  docker_removal/        removes Docker if present (it conflicts with k3s)
  k3s_defaults/          shared settings such as k3s_version
  k3s_server/            installs the control plane, saves ./kubeconfig
  k3s_agent/             installs workers and joins them with the server's token
  k3s_addons/            NFS CSI driver and storage classes
apps/demo/               failover demo
docs/
  setup.md               step-by-step setup from bare machines
  operations.md          runbook: day-to-day commands
```

Settings and their defaults are in `roles/*/defaults/main.yml`. Override any
of them in `inventory.yml`.

Secrets stay out of the repo: `inventory.yml`, `kubeconfig`, `.ssh/` and
public keys are gitignored, and the k3s join token never leaves the nodes.

## How it works

**Ansible** describes the state each machine should be in. Each role is a
list of tasks such as "this package is installed" or "this file has this
content". Running it twice changes nothing the second time.

**k3s** is a full Kubernetes distribution packed into one binary. It bundles
containerd (runs containers), flannel (pod networking across nodes), CoreDNS
(service names) and Traefik (ingress: HTTP routing by hostname). Its
settings live in `/etc/rancher/k3s/config.yaml`, which the roles template.

**The server** stores the cluster's desired state ("3 copies of whoami") and
runs controllers that keep making reality match it. **Workers** run the
kubelet, which starts whatever pods the scheduler assigns to that node.

**Failover.** Each node's kubelet sends a heartbeat. When a node stops
answering it is marked NotReady, and after `k3s_failover_seconds` (30 here,
300 upstream) its pods are evicted and the Deployment controller creates
replacements on healthy nodes.

**Storage.** A pod asks for storage with a PersistentVolumeClaim. The
StorageClass tells the NFS CSI driver to create a folder on the NAS and mount
it into the pod on whatever node it runs. Because the data is on the NAS, the
pod can move between nodes and keep it. Deleting a claim archives its folder
rather than erasing it.

**Auto-deploy manifests.** Files in
`/var/lib/rancher/k3s/server/manifests/` on the server are applied
automatically. The storage add-on is installed this way, including a
`HelmChart` resource that k3s's built-in Helm controller installs.

**The front door.** MetalLB gives Traefik's LoadBalancer service a floating
address from a pool you reserve (`ingress_ip`). One node answers ARP requests
for it; if that node dies, another takes over within seconds and announces
itself with a gratuitous ARP, the same idea as VRRP and keepalived. The
address is never configured on a network interface: the speaker answers ARP
from userspace and kube-proxy forwards the packets. Traefik runs two replicas
on different nodes and routes each request by hostname, so one DNS record per
app (or a wildcard) points everything at one address. k3s's built-in
ServiceLB, which publishes services on every node's own address instead, is
turned off. See which node holds the address with
`kubectl get servicel2statuses -A`.

**Network changes without a console.** Switching a remote machine's network
config is the classic way to lock yourself out. The network role applies a
new config through a small script that rolls it back after two minutes unless
Ansible reconnects and confirms, like `netplan try` without a terminal.

## Try failover

```bash
kubectl apply -f apps/demo/demo.yaml
kubectl -n demo get pods -o wide           # note which node runs logger
curl http://<ingress_ip>/                  # whoami answers; Name: is the node

# Simulate a node dying: stop k3s AND every container on it.
# (Stopping only the k3s-agent service leaves the containers running, so the
# old pod keeps writing next to its replacement.)
ssh ansible@<that node> sudo /usr/local/bin/k3s-killall.sh
kubectl get nodes -w                       # NotReady after about 50 seconds
kubectl -n demo get pods -o wide -w        # replaced about 30 seconds later

# The log continues on the new node, from the same NAS folder
kubectl -n demo exec deploy/logger -- tail /data/log.txt

ssh ansible@<that node> sudo systemctl start k3s-agent
```

If `logger` is on the server, failover will not move it (see "What survives
what"). Move it to a worker first:

```bash
kubectl cordon <server>; kubectl -n demo rollout restart deploy/logger; kubectl uncordon <server>
```

Pulling the power cord is the more honest test.

Measured on this cluster: killing the node that held the floating IP moved it
to another node within 5 to 9 seconds, without a failed request.

Lessons the demo teaches:

- **A floating IP fixes the address, not what is behind it.** A pod on a
  dead node stays in its service's endpoints until the node is marked
  NotReady (about 50 seconds). Until then, a share of requests is still sent
  to it and times out. Spreading replicas, Traefik's retry middleware, or a
  shorter `node-monitor-grace-period` narrow that window.

- **Single-writer apps need `strategy: Recreate`.** A Deployment's default
  rolling update starts the new pod before stopping the old one, so for a
  while both write to the same volume. Databases and most home-server apps
  must use Recreate (see `logger` in the demo).
- **Handle SIGTERM.** Kubernetes asks a container to stop, then kills it
  after 30 seconds. A process that ignores the request makes every restart
  take 30 seconds.
- **Kubernetes does not rebalance.** After a node returns, pods stay where
  they were moved. New pods use it; `kubectl rollout restart` spreads a
  Deployment again.

## Operations

Day-to-day commands (logging in, health checks, logs, storage, maintenance,
backups, troubleshooting) are in [docs/operations.md](docs/operations.md).

## Ideas for what to learn next

- Deploy something real with a Helm chart (Gitea, Home Assistant, Uptime Kuma).
  Many home-server apps keep their data in SQLite, which can corrupt over NFS
  when its file locking misbehaves: give those `strategy: Recreate`, a single
  replica, and backups, or run their database somewhere else.
- TLS for ingress with cert-manager.
- Automatic DNS for apps: forward your lab domain from the router to CoreDNS
  with the k8s_gateway plugin, so every Ingress hostname resolves by itself.
- Run CoreDNS with several replicas on the workers, so service names survive
  the server going down.
- MetalLB in BGP mode, peering with your router, so traffic spreads across
  all nodes instead of entering through one.
- Three servers with embedded etcd for a highly available control plane.
- Longhorn: replicated storage on the nodes' own disks, removing the NAS as
  a single point of failure for some volumes.
- GitOps with Flux or Argo CD, so the cluster deploys itself from this repo.
- Monitoring with kube-prometheus-stack (Prometheus and Grafana).
