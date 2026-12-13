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

**A GitHub account (or any git host).** Flux deploys the cluster's add-ons
and apps from your own copy of this repository, so you need a fork that the
nodes can reach. A public fork needs no credentials; see the note in step 5
for a private one.

## 2. Prepare the control machine

```bash
# Ansible (pipx or uv keep it out of your system Python)
pipx install --include-deps ansible      # or: uv tool install --with ansible ansible-core

# sshpass: only for the first, password-based connection in bootstrap
sudo apt install sshpass                 # macOS: brew install hudochenkov/sshpass/sshpass

# kubectl: https://kubernetes.io/docs/tasks/tools/
# flux CLI (optional, for status and forcing a sync): https://fluxcd.io/flux/installation/
# sops and age, for encrypted secrets:
#   https://github.com/getsops/sops/releases  https://github.com/FiloSottile/age/releases

# Fork this repository on GitHub, then clone your fork
git clone <your fork> && cd <repo>
ansible-galaxy collection install -r ansible/requirements.yml
```

Create a dedicated SSH key for Ansible. The playbooks look for it at
`~/.ssh/ansible_key`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/ansible_key -C ansible
```

Create an age key for encrypted secrets. The private key stays in `.secrets/`
(gitignored) and is copied into the cluster; the public key goes in
`.sops.yaml`, replacing the one there, so secrets you encrypt are readable by
your cluster and nobody else's:

```bash
mkdir -p .secrets
age-keygen -pq=false -o .secrets/age.agekey      # prints "Public key: age1..."
# put that public key on the age: line of .sops.yaml, then:
rm kubernetes/apps/demo/secret.sops.yaml          # encrypted with the old key
sed -i '/secret.sops.yaml/d' kubernetes/apps/demo/kustomization.yaml
git commit -am "Use my own age key" && git push
```

**Back up `.secrets/age.agekey` now**, in a password manager. Without it the
secrets in your repository cannot be decrypted, by you or by a rebuilt cluster.
(`-pq=false` makes a classic key; Flux does not read age's newer post-quantum
keys yet.)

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
LoadBalancer services: one becomes the address all web traffic enters
through (`ingress_ip`), another the cluster's DNS server for app names
(`dns_ip`, step 10). Nothing in the router needs configuring for them,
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
the floating IP block and `ingress_ip` (step 4), the NFS export paths
(`showmount -e <nas address>` lists them), `flux_git_url` (your fork's HTTPS
URL), `apps_domain` and `dns_ip` (step 10). The file is gitignored, so it never ends
up in a commit; Ansible passes the values Flux needs into the cluster.

A **private** fork works too, but Flux then needs a read-only deploy key or
token: see [Flux's docs on Git credentials](https://fluxcd.io/flux/components/source/gitrepositories/#secret-reference).
This repository does not set that up.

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
6. **storage_classes:** your NFS shares as StorageClasses.
7. **flux:** installs Flux, gives it the age key and your settings, and points
   it at your fork. Flux then deploys `kubernetes/` in order: MetalLB and the
   NFS driver, the address pool, Traefik behind `ingress_ip`, the DNS server
   and ExternalDNS behind `dns_ip`, and the demo app. The play waits until
   all of it is healthy.

`run-site.sh` is safe to rerun at any time: it changes only what has drifted
and never reboots. Changes to `kubernetes/` do not need it at all: commit
and push, and Flux applies them within a minute or two. OS updates are separate: `cd ansible && ansible-playbook upgrade.yml`
patches one node at a time, moving its pods away first.

## 9. Check it works

```bash
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide            # every node Ready
kubectl get pods -A                  # everything Running or Completed
kubectl get storageclass             # your NFS classes, one marked (default)
flux get kustomizations              # every layer Ready, at your latest commit
flux get helmreleases -A             # metallb, csi-driver-nfs, traefik
kubectl get svc -n traefik traefik   # EXTERNAL-IP is your ingress_ip
curl http://<ingress_ip>/            # whoami from the demo app answers
```

## 10. Names for your apps

Traefik routes by hostname, so each app gets a name like
`whoami.lab.example.com`. You never add these by hand: the cluster runs its
own DNS server for `apps_domain`, and **ExternalDNS** adds a record for every
Ingress host (and removes it when the Ingress goes), usually within a minute.

Use a subdomain of a domain you own (`lab.example.com`): later it can get real
HTTPS certificates. Otherwise use `lab.home.arpa`, the suffix reserved for home
networks. Nothing changes in your public DNS for this step.

**Point your router at it.** Your router keeps answering everything else, and
forwards just this one domain to `dns_ip` (often called conditional
forwarding):

| Router | Where |
|---|---|
| UniFi | Settings > Policy Engine (or Routing) > DNS: a **Forward Domain** record, domain `lab.example.com`, server `<dns_ip>` |
| pfSense, OPNsense (Unbound) | Services > DNS Resolver: a **Domain Override** for `lab.example.com` to `<dns_ip>` |
| Pi-hole, dnsmasq | `server=/lab.example.com/<dns_ip>` |
| AdGuard Home | Upstream DNS servers: `[/lab.example.com/]<dns_ip>` |

Remove any records you added by hand for names under the domain first: most
routers answer their own records before forwarding.

**Check it, from any machine on the network:**

```bash
dig +short whoami.lab.example.com @<dns_ip>    # straight from the cluster's DNS server
dig +short whoami.lab.example.com              # through your router: should match
curl http://whoami.lab.example.com/
```

If the first works and the second does not, the router is not forwarding, or
it is filtering private addresses in DNS answers (DNS rebinding protection):
allow `lab.example.com` in that setting.

Then try a failover with the demo: see "Try failover" in the
[README](../README.md#try-failover). For day-to-day commands, see the
[operations runbook](operations.md).

## Moving nodes to another network or VLAN

The `network` role includes a watchdog that renews DHCP when the gateway stops
answering, so a node picks up its new address by itself when its switch port
moves to another VLAN, with no console needed. It is off by default.

1. Set `network_watchdog: true` in `inventory.yml` and run
   `ansible-playbook network.yml` from `ansible/`.
2. In the router, create the new network and move each node's reservation to it.
3. Move the switch ports. Within about two minutes each node has its new address.
4. Update the addresses in `inventory.yml` and the NAS's NFS rules.
5. Set `network_watchdog: false` and run `ansible-playbook network.yml` (from `ansible/`) again.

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
| `run-site.sh` stops at "Wait for every Flux layer to be healthy" | `flux get kustomizations` names the layer and the error. Common: `flux_git_url` wrong or the fork is private, or `kubernetes/` not pushed yet |
| A Kustomization says "variable not set" or an address is empty | A `${NAME}` in a manifest has no matching key in the `cluster-settings` ConfigMap (ansible/roles/flux/templates) |
| A Kustomization says "failed to decrypt" or "no key could decrypt" | The secret was encrypted with a different age key than `.secrets/age.agekey`. Re-encrypt it with your key (step 2) |
| Moved an existing cluster off k3s's bundled Traefik, and the new Traefik's EXTERNAL-IP stays `<pending>` ("address also in use by kube-system/traefik") | The old Service is stuck deleting on a finalizer nothing clears once ServiceLB is off: `kubectl -n kube-system patch svc traefik --type=json -p='[{"op":"remove","path":"/metadata/finalizers"}]'` |
| An app's name does not resolve | `dig whoami.lab.example.com @<dns_ip>`: if that fails too, `kubectl -n dns logs deploy/external-dns` (does it see the Ingress? can it update BIND?) and `kubectl -n dns logs deploy/bind` |
