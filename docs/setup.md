# Setup guide

From bare machines and a NAS to a running cluster. Plan on an hour or two the
first time, most of it installing Ubuntu.

## 1. What you need

**Nodes: two or more x86_64 machines.** Small office PCs or mini PCs work well.
One becomes the k3s server (control plane), the rest workers.

| | Minimum | Comfortable |
|---|---|---|
| Server | 2 cores, 4 GB RAM, 32 GB disk | 4+ cores, 8+ GB |
| Worker | 2 cores, 2 GB RAM, 32 GB disk | 4+ cores, 8+ GB |

Three or more workers lets pods fail over with room to spare. Mixed hardware
is fine, but plan so your apps still fit if the biggest worker dies.

**A NAS (or any Linux box) that serves NFS.** Synology, QNAP, TrueNAS, UGREEN
and plain Linux all work. One share is enough; a second (for example SSD and
HDD) gives you two storage tiers.

**A router that can reserve DHCP addresses by MAC address.** Nearly all can
(UniFi, pfSense, OPNsense, OpenWrt, most consumer routers). The playbooks set
nodes to DHCP and expect the router to hand each one the same address.

**A control machine** to run Ansible from: Linux, macOS, or Windows with WSL.

## 2. Prepare the control machine

```bash
# Ansible (pipx or uv keep it out of your system Python)
pipx install --include-deps ansible      # or: uv tool install --with ansible ansible-core

# sshpass: only for the first, password-based connection in bootstrap
sudo apt install sshpass                 # macOS: brew install hudochenkov/sshpass/sshpass

# kubectl: https://kubernetes.io/docs/tasks/tools/

git clone <this repo> && cd <repo>
ansible-galaxy collection install -r requirements.yml
```

Create a dedicated SSH key for Ansible. The playbooks look for it at
`~/.ssh/ansible_key`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/ansible_key -C ansible
```

## 3. Install Ubuntu on each node

Install **Ubuntu Server 24.04 LTS** on every node:

- Turn on **Install OpenSSH server** when the installer offers it.
- Create any first user (for example `ubuntu`) with a password. Bootstrap
  uses it once to set up the `ansible` user, and you can remove it later.
- Leave networking on DHCP.
- Skip the snaps the installer offers; k3s brings what it needs.

Write down each machine's **MAC address** (`ip link`, or your router's client
list) and its current DHCP address.

## 4. Reserve addresses in your router

**A block for the floating IP.** Pick a few unused addresses outside your
router's DHCP range, for example `.240` to `.250`. MetalLB hands these out to
LoadBalancer services; the first becomes the address all web traffic enters
through (`ingress_ip`). Nothing in the router needs configuring for them,
they just must not be handed out by DHCP or used by anything else.

**One reservation per node.** For each node, create a DHCP reservation (also called a fixed IP or static
lease) that ties its MAC address to the address you want it to keep. Do the
same for the NAS, or give the NAS a static address in its own settings.

Why: the playbooks put nodes on DHCP, so the router is the single place
addresses are managed. Changing a node's address, or moving the lab to
another VLAN, then happens in the router rather than on each machine.

If a reservation is missing, nothing breaks: when the playbook switches a node
to DHCP it waits two minutes to reach the node at its inventory address, and
if it cannot, the node rolls back to its previous network config by itself.

## 5. Describe your setup

```bash
cp inventory.example.yml inventory.yml
```

Edit `inventory.yml`: the node names and reserved addresses, the NAS address,
the floating IP block and `ingress_ip` (step 4), and the NFS export paths (`showmount -e <nas address>` lists them). The file is
gitignored, so it never ends up in a commit.

## 6. Prepare the NAS

For **each** share, add an NFS permission rule:

| Setting | Value | Why |
|---|---|---|
| Client / host | Each node's address, or your lab subnet (for example `192.168.50.0/24`) | Only the cluster may mount the share |
| Access | Read/Write | The cluster creates a folder per volume |
| Squash | **None** (often labelled "No mapping" or `no_root_squash`) | The storage driver runs as root, and many apps change ownership of their data folder when they start (Postgres, for example). With root squashed, those changes fail and the app crashes in a loop. |
| Sync | Sync is safest; async is faster | Async can lose recent writes if the NAS loses power. Fine for experiments; use sync for databases you care about. |

Where vendors keep the setting:

- **Synology DSM:** Control Panel, Shared Folder, edit, NFS Permissions. Squash: "No mapping".
- **TrueNAS:** Shares, NFS, edit, Advanced: Maproot User `root`, Maproot Group `root` (or `wheel`).
- **UGREEN UGOS Pro:** turn NFS on in Control Panel, File Service, NFS. The rules
  are in the **Files** app: right-click the folder, Properties, NFS Permissions.
  UGREEN's own guide suggests "Map all users to admin"; pick **"No mapping"**
  for Kubernetes instead.
- **Plain Linux** (`/etc/exports`): `/srv/fast 192.168.50.0/24(rw,sync,no_root_squash,no_subtree_check)`

The security trade-off: with no root squash, root on any allowed client has
full control of the share. That is why the rule should list only your nodes.

Check from any node once it is bootstrapped (step 7):

```bash
showmount -e <nas address>       # your shares should list the node addresses or subnet
```

## 7. Bootstrap each node

Bootstrap connects once with the installer user and password, then sets the
hostname, creates the `ansible` user with your key and passwordless sudo,
updates packages and reboots:

```bash
bash run-bootstrap.sh
```

It asks for the node's name (as in `inventory.yml`), its current address and
the installer user, then for that user's SSH and sudo passwords. Repeat for
every node. Afterwards this should answer from every node:

```bash
ansible k3s_cluster -m ping
```

## 8. Build the cluster

```bash
bash run-site.sh
```

What happens, in order (about 10 minutes):

1. **network:** switches each node to DHCP, with automatic rollback (step 4).
2. **common:** packages, swap off, kernel settings for container networking.
3. **docker_removal:** removes Docker and its images and volumes if present (k3s brings its own
   container runtime, and Docker's firewall rules break pod networking).
4. **k3s_server:** installs the control plane and saves `./kubeconfig`.
5. **k3s_agent:** installs the workers and joins them to the server.
6. **k3s_addons:** installs the NFS storage driver and your storage classes,
   MetalLB with your address pool, and configures Traefik (two replicas on
   different nodes, behind `ingress_ip`).

`run-site.sh` is safe to rerun at any time: it changes only what has drifted
and never reboots. OS updates are separate: `ansible-playbook upgrade.yml`
patches one node at a time, moving its pods away first.

## 9. Check it works

```bash
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide            # every node Ready
kubectl get pods -A                  # everything Running or Completed
kubectl get storageclass             # your NFS classes, one marked (default)
kubectl get svc -n kube-system traefik   # EXTERNAL-IP is your ingress_ip
curl http://<ingress_ip>/            # 404 from Traefik until an app is deployed
```

## 10. Names for your apps

Traefik routes by hostname, so each app gets a name like
`whoami.lab.example.com`. Your router's local DNS should answer those names
with `ingress_ip`. A subdomain of a domain you own is best: it can later get
real HTTPS certificates. Otherwise use `lab.home.arpa`, the suffix reserved
for home networks.

- **If your DNS supports wildcards** (pfSense, OPNsense, Pi-hole with
  dnsmasq, AdGuard Home): one record, `*.lab.example.com -> <ingress_ip>`.
- **If it does not** (UniFi, many consumer routers): one A record,
  `ingress.lab.example.com -> <ingress_ip>`, plus a CNAME per app,
  `whoami.lab.example.com -> ingress.lab.example.com`. If the address ever
  changes, you edit only the A record.

Test name routing before DNS is set up:
`curl -H 'Host: whoami.lab.example.com' http://<ingress_ip>/`

Then deploy the demo and try a failover: see "Try failover" in the
[README](../README.md#try-failover). For day-to-day commands, see the
[operations runbook](operations.md).

## Moving nodes to another network or VLAN

The `network` role includes a watchdog that renews DHCP when the gateway stops
answering, so a node picks up its new address by itself when its switch port
moves to another VLAN, with no console needed. It is off by default.

1. Set `network_watchdog: true` in `inventory.yml` and run
   `ansible-playbook network.yml`.
2. In the router, create the new network and move each node's reservation to it.
3. Move the switch ports. Within about two minutes each node has its new address.
4. Update the addresses in `inventory.yml` and the NAS's NFS rules.
5. Set `network_watchdog: false` and run `ansible-playbook network.yml` again.

Do this before installing k3s, or be ready to reinstall it: k3s records node
addresses in its certificates and configuration.

## Troubleshooting setup

| Problem | Fix |
|---|---|
| Bootstrap: "to use the 'ssh' connection type with passwords, you must install the sshpass program" | Install sshpass (step 2) |
| `ansible ... -m ping` fails with "Permission denied (publickey)" | The node was not bootstrapped, or `~/.ssh/ansible_key` is not the key you bootstrapped with |
| SSH refuses the key: "UNPROTECTED PRIVATE KEY FILE" | `chmod 600 ~/.ssh/ansible_key` (common when the key sits on a Windows drive under WSL) |
| network role fails at "Wait for the node to answer again" | The router gave the node a different address than the inventory says. It has already rolled back; fix the reservation and rerun |
| Pods with volumes stuck in ContainerCreating | NFS rules on the NAS: test with `showmount -e <nas>` and a manual `mount` from a node |
| Apps crash with "permission denied" on their data folder | The share squashes root; set no root squash (step 6) |
