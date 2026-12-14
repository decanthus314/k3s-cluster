# k3s homelab

[![validate](https://github.com/decanthus314/k3s-cluster/actions/workflows/validate.yml/badge.svg)](https://github.com/decanthus314/k3s-cluster/actions/workflows/validate.yml)

Ansible and Flux that turn a few small PCs and a NAS into a Kubernetes
cluster for running home services and learning how container orchestration
works.

Bring two or more machines running Ubuntu Server 24.04 and a NAS that serves
NFS. You describe them in one file, Ansible builds the machines and k3s, and
Flux deploys everything else from this repository:

- a **k3s** cluster: one control-plane server plus workers
- **failover**: when a worker dies, its pods restart on the others within
  about a minute and a half
- **shared storage**: app volumes live on the NAS, so pods keep their data
  when they move between nodes
- **a front door**: one floating IP (MetalLB) in front of Traefik, which
  routes each hostname to its app, so `app.lab.example.com` keeps working
  when the node that held the address dies
- **GitOps**: the platform add-ons and your apps live in `kubernetes/`, and
  Flux keeps the cluster matching it. Deploying is `git push`; manual changes
  are reverted
- **encrypted secrets**: passwords are committed encrypted with SOPS and age,
  and only the cluster can decrypt them
- **automatic DNS**: every app's hostname is published by ExternalDNS to a DNS
  server in the cluster, which your router forwards your lab domain to
- a **demo app** to watch failover happen
- a **dashboard** (Headlamp, with its Flux plugin) to see all of it in a browser
- **network isolation**: each namespace denies traffic by default and allows
  only what its apps need, and CI fails any namespace without that baseline

The repo is written to be read: every role, template and setting explains
what it does and why.

## What this is, and what it isn't

**It is** a learning lab and a home for self-hosted services:

- one k3s server plus one or more workers, with failover between workers
- persistent storage on a NAS you already have
- readable Ansible and Kubernetes manifests that you are meant to open and change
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
- **Hardened for production or the internet.** It mostly uses k3s defaults.
  NFS trusts the nodes (no root squash, no Kerberos), and the admin kubeconfig
  has full control. Network policies isolate each namespace (see
  [docs/operations.md](docs/operations.md#network-policies)), but `traefik`
  and `dns` may still connect out anywhere, `flux-system` has only Flux's own
  policies, and `kube-system` and `metallb-system` are not locked down. Keep it on a private network or
  VLAN, and put nothing on the internet without adding TLS and authentication
  first.
- **Backed up for you.** App data on the NAS and the cluster state on the
  server both need your own backups (see [docs/operations.md](docs/operations.md)).
- **For shared machines.** It takes over the nodes' networking, turns off
  swap and removes Docker with its data.
- **Tested elsewhere.** Other distributions (it relies on apt and netplan),
  ARM boards such as Raspberry Pi, and other k3s versions may need changes.

## Quick start

Fork this repository first: Flux deploys from your fork, so your changes are
what the cluster runs.

```bash
git clone <your fork> && cd <repo>
ansible-galaxy collection install -r ansible/requirements.yml
ssh-keygen -t ed25519 -f ~/.ssh/ansible_key -C ansible
mkdir -p .secrets && age-keygen -pq=false -o .secrets/age.agekey
                     # key for encrypted secrets: put the public key in .sops.yaml,
                     # commit and push (docs/setup.md step 2)
cp inventory.example.yml inventory.yml   # then fill in your machines, NAS and fork URL
bash run-bootstrap.sh                       # once per fresh Ubuntu node
bash run-site.sh                            # builds the cluster and starts Flux
export KUBECONFIG=$PWD/kubeconfig
flux get all -A                             # watch Flux deploy the rest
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
  until it is back, and Flux pauses with it. Pods on the workers keep running,
  including Traefik (which prefers workers), but k3s places CoreDNS (service
  names) on any node, often the server, so lookups between services may stop.
- **The NAS dies:** every app that stores data stops.

Making those highly available too is a good next project: see the list at the
end. Until then, this is a cluster that rides out a worker failure, not one
without single points of failure.

## Repo map

```
run-site.sh              builds or updates the machines, k3s and Flux; safe to rerun
run-bootstrap.sh         first-time setup of one fresh Ubuntu node
.github/workflows/       CI: validates every pull request before Flux can deploy it
scripts/                 the CI checks, runnable locally (docs/operations.md)
inventory.example.yml    template for your machines, NAS and fork: copy to inventory.yml
ansible/                 the machines: everything below the cluster (run from here)
  ansible.cfg            Ansible settings; found because the scripts cd here
  site.yml               builds or updates everything; safe to rerun, never reboots
  preflight.yml          sanity checks on the inventory, run before anything else
  upgrade.yml            rolling OS upgrade: drain, patch, reboot, uncordon, one node at a time
  network.yml            DHCP config with automatic rollback, optional VLAN-move watchdog
  bootstrap.yml          first-time setup of a fresh Ubuntu node
  roles/
    network/             netplan via DHCP, safe apply with rollback, DHCP watchdog
    common/              packages, swap off, kernel settings for container networking
    docker_removal/      removes Docker if present (it conflicts with k3s)
    k3s_defaults/        shared settings such as k3s_version and k3s_disable
    k3s_server/          installs the control plane, saves ./kubeconfig
    k3s_agent/           installs workers and joins them with the server's token
    storage_classes/     StorageClasses for your NAS shares (from inventory.yml)
    flux/                installs Flux, points it at your fork, hands it the age key
kubernetes/              the cluster: everything Flux deploys
  flux/                  entry point: the layers below and the order they apply in
  infrastructure/
    controllers/         MetalLB, NFS CSI driver (HelmReleases)
    configs/             MetalLB address pool (needs the controllers' CRDs)
    ingress/             Traefik behind the floating IP
    dns/                 BIND (authoritative for apps_domain) and ExternalDNS
  apps/                  one folder per app; demo/ is the failover demo
.sops.yaml               which files SOPS encrypts, and with which age public key
docs/
  setup.md               step-by-step setup from bare machines
  operations.md          runbook: day-to-day commands
```

Run Ansible commands from `ansible/` (`cd ansible && ansible-playbook upgrade.yml`),
so that its `ansible.cfg` is used. The files you keep and edit yourself,
`inventory.yml`, `kubeconfig` and `.secrets/`, stay at the top level.

Settings and their defaults are in `ansible/roles/*/defaults/main.yml`.
Override any of them in `inventory.yml`.

Secrets stay out of the repo: `inventory.yml`, `kubeconfig`, `.ssh/`, `.secrets/`
(the age key) and public keys are gitignored, and the k3s join token never
leaves the nodes. Site-specific values (addresses, domain) reach Flux through
a `cluster-settings` ConfigMap that Ansible creates from `inventory.yml`, and
manifests refer to them as `${INGRESS_IP}`, `${LB_ADDRESS_POOL}`, `${DOMAIN}`,
`${DNS_IP}` and `${API_SERVER_IP}`.

## How it works

**Two tools, two jobs.** Ansible pushes configuration to machines: the OS,
networking, k3s itself, and Flux. Flux runs inside the cluster and pulls
everything above that from git. Ansible runs when you change a machine; Flux
runs all the time.

**Ansible** describes the state each machine should be in. Each role is a
list of tasks such as "this package is installed" or "this file has this
content". Running it twice changes nothing the second time.

**k3s** is a full Kubernetes distribution packed into one binary. It bundles
containerd (runs containers), flannel (pod networking across nodes), CoreDNS
(service names) and some optional add-ons. Its settings live in
`/etc/rancher/k3s/config.yaml`, which the roles template. The bundled
Traefik, ServiceLB and local storage are turned off (`k3s_disable`); Flux
installs their replacements.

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

**GitOps with Flux.** Ansible installs Flux and points it at your fork
(`flux_git_url`). Every minute Flux checks the repository; when something
changed, it renders `kubernetes/` and applies it, and every ten minutes it
re-applies everything so manual changes are undone. The layers in
`kubernetes/flux/` apply in order, each waiting for the one before it to be
healthy: controllers (MetalLB, NFS driver), then configs (the address pool,
which needs MetalLB's CRDs), then ingress (Traefik, which needs the pool for
its IP), then apps. Platform components are `HelmRelease` objects: Flux's Helm
controller installs and upgrades the chart versions they pin.

**Encrypted secrets.** SOPS encrypts the values (not the keys) of Kubernetes
Secrets in files named `*.sops.yaml`, using the age public key in
`.sops.yaml`. Flux decrypts them in the cluster with the private key, which
Ansible stores as the `sops-age` Secret. Anyone can encrypt; only the cluster
and you can decrypt. See [docs/operations.md](docs/operations.md#secrets).

**Auto-deploy manifests.** Files in
`/var/lib/rancher/k3s/server/manifests/` on the server are applied by k3s
itself. Ansible uses this for what must exist before Flux: Flux's own
install, the cluster settings, and the storage classes.

**The front door.** MetalLB gives Traefik's LoadBalancer service a floating
address from a pool you reserve (`ingress_ip`). One node answers ARP requests
for it; if that node dies, another takes over within seconds and announces
itself with a gratuitous ARP, the same idea as VRRP and keepalived. The
address is never configured on a network interface: the speaker answers ARP
from userspace and kube-proxy forwards the packets. Traefik runs two replicas
on different nodes and routes each request by hostname, so every app name
points at one address. k3s's built-in
ServiceLB, which publishes services on every node's own address instead, is
turned off. See which node holds the address with
`kubectl get servicel2statuses -A`.

**DNS for apps (split horizon).** The cluster is authoritative for your lab
domain: a BIND server behind its own floating IP (`dns_ip`) answers for it,
and your router forwards just that domain there. ExternalDNS watches Ingress
objects and writes a record for each hostname into BIND with RFC 2136 dynamic
updates, signed with a key (TSIG) that Ansible generates and keeps out of git.
It also writes ownership records (TXT), so it only ever changes names it
created. The names exist only on your network; nothing is published in public
DNS. RFC 2136 is the same protocol enterprise DNS (BIND, Infoblox, Windows DNS)
accepts, and ExternalDNS also speaks to cloud DNS services.

**Network changes without a console.** Switching a remote machine's network
config is the classic way to lock yourself out. The network role applies a
new config through a small script that rolls it back after two minutes unless
Ansible reconnects and confirms, like `netplan try` without a terminal.

## Try failover

Flux deploys the demo from `kubernetes/apps/demo/`.

```bash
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
- A secondary DNS server: a second BIND that copies the zone from the first
  with zone transfers (NOTIFY/IXFR), so app names survive losing the primary.
- Run CoreDNS with several replicas on the workers, so service names survive
  the server going down.
- MetalLB in BGP mode, peering with your router, so traffic spreads across
  all nodes instead of entering through one.
- Three servers with embedded etcd for a highly available control plane.
- Longhorn: replicated storage on the nodes' own disks, removing the NAS as
  a single point of failure for some volumes.
- Renovate: pull requests whenever a pinned chart, image, tool or action has a
  new version, each one checked by CI before you merge it.
- Let Flux manage itself: commit its install manifests (`flux install --export`)
  under `kubernetes/flux/` so Flux upgrades from git like everything else, with
  Ansible installing it only the first time. That is what `flux bootstrap`
  does, minus the write token, and what Headlamp's Flux plugin checks for when
  it shows "Bootstrapped" and a version. The catch: a bad upgrade can break the
  tool that would roll it back, so recovery means rerunning Ansible.
- Notifications: Flux's notification controller can post sync failures to
  Discord, Slack or a webhook.
- Monitoring with kube-prometheus-stack (Prometheus and Grafana). Its
  Prometheus needs a policy in each namespace it scrapes.
- Tighter egress: limit `traefik` and `dns` to what they connect to, and
  apps that call outside services to particular hostnames, with Cilium's FQDN
  policies or an egress proxy (plain NetworkPolicy only knows addresses and
  ports).
- Root squash or a separate export per app on the NAS, so a node, or a pod
  that slips past its policies, cannot read every app's data.
