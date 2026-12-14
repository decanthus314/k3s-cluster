# Operations runbook

Everyday commands for checking on and looking after the cluster. Each section
says what the commands tell you, so you learn the system as you use it.

Examples use the names and addresses from `inventory.example.yml`: the server
is `server1` at `192.168.50.20`, workers are `worker1` to `worker3`, and the NAS
is at `192.168.50.10`. Substitute your own from `inventory.yml`.

## Getting in

**Option A: from your PC (recommended for daily use).** `run-site.sh` writes
`./kubeconfig`, which holds the cluster's admin credentials. Point kubectl at it:

```bash
export KUBECONFIG=~/path/to/repo/kubeconfig
kubectl get nodes
```

**Option B: on the manager.** k3s ships its own kubectl, and the admin config
on the server is readable by root only, so use sudo:

```bash
ssh -i ~/.ssh/ansible_key ansible@192.168.50.20
sudo kubectl get nodes
```

The examples below write `kubectl`; add `sudo` in front when on the manager.

Handy shortcuts for your shell profile:

```bash
alias k=kubectl
alias kgp='kubectl get pods -A -o wide'
source <(kubectl completion bash)      # tab completion for resource names
complete -o default -F __start_kubectl k
```

## Daily health check

```bash
kubectl get nodes -o wide                       # all should be Ready
kubectl get pods -A -o wide | grep -v -E 'Running|Completed'   # anything unhealthy
kubectl top nodes                               # CPU and memory per node
kubectl get events -A --sort-by=.lastTimestamp | tail -20      # recent trouble
flux get all -A --status-selector ready=false   # anything Flux could not apply
```

What healthy looks like: every node `Ready`, the grep shows only the header
line, and Flux lists nothing. `kubectl top` needs metrics-server, which k3s includes.

## Nodes

```bash
kubectl get nodes -o wide            # status, IP, OS, kernel, k3s version
kubectl describe node worker1        # conditions, capacity, allocated resources, events
kubectl top nodes                    # live CPU and memory use
kubectl get pods -A -o wide --field-selector spec.nodeName=worker1   # what runs where
```

In `describe node`, read **Conditions** (MemoryPressure, DiskPressure,
PIDPressure should be False; Ready should be True) and **Allocated resources**
(how much of the node pods have reserved).

## Workloads

```bash
kubectl get deploy,sts,ds -A         # Deployments, StatefulSets, DaemonSets
kubectl get pods -n demo -o wide     # pods in one namespace, with node and IP
kubectl describe pod <pod> -n demo   # why it is Pending or crashing: see Events at the bottom
kubectl logs <pod> -n demo           # container output
kubectl logs <pod> -n demo -f        # follow live
kubectl logs <pod> -n demo --previous   # output from before the last crash
kubectl logs deploy/whoami -n demo   # logs from one pod of a deployment
kubectl exec -it <pod> -n demo -- sh # a shell inside the container
kubectl top pods -A                  # CPU and memory per pod
```

Common pod states and what they mean:

| Status | Meaning | First thing to check |
|---|---|---|
| Pending | No node can take it yet | `describe pod`: not enough CPU or memory, or a volume not bound |
| ContainerCreating | Pulling the image or mounting volumes | `describe pod`; NFS permissions if it is a volume |
| CrashLoopBackOff | Starts, then exits, repeatedly | `logs --previous` |
| ImagePullBackOff | Image name or tag wrong, or registry unreachable | `describe pod` |
| OOMKilled | Hit its memory limit | Raise `resources.limits.memory` |

Changing workloads: **edit the files in `kubernetes/` on a branch, open a pull
request, and merge it once CI passes.** `main` only accepts changes through
pull requests (see "Checks before merge"); Flux applies a merge within a
minute or two. Changes made with
`kubectl apply`, `edit` or `scale` to anything Flux manages are reverted at
its next pass (within ten minutes); that is the point.

Safe by hand, because they do not change the desired state:

```bash
kubectl rollout restart deploy/whoami -n demo  # replace pods one by one
kubectl rollout status deploy/whoami -n demo   # wait for it to finish
kubectl delete pod <pod> -n demo               # its Deployment makes a new one
```

## GitOps (Flux)

```bash
flux get kustomizations              # each layer: Ready, and the commit it applied
flux get helmreleases -A             # charts and their versions
flux get sources all -A              # the git repository and Helm repositories
flux reconcile kustomization flux-system --with-source   # sync now, don't wait
flux logs --level=error --since=1h   # what went wrong
kubectl -n flux-system get configmap cluster-settings -o yaml   # values for ${NAME}
```

Without the flux CLI: `kubectl get kustomizations,helmreleases -A`.

**Adding an app:** a folder under `kubernetes/apps/` with its manifests and a
`kustomization.yaml` listing them, plus one line in
`kubernetes/apps/kustomization.yaml`. Use `${DOMAIN}` in Ingress hosts. Give
data volumes the `kustomize.toolkit.fluxcd.io/prune: disabled` annotation and
single-writer apps `strategy: Recreate` (see the demo).

**Removing an app:** delete its line from `kubernetes/apps/kustomization.yaml`
and push. Flux deletes what it created.

**Pausing Flux** while you experiment by hand, then handing control back
(which reverts your experiment):

```bash
flux suspend kustomization apps
flux resume kustomization apps
```

**Upgrading a chart:** change `version:` in its HelmRelease and push. If an
upgrade fails, Flux rolls it back and retries up to three times;
`flux get helmreleases -A` shows the result.

**Upgrading Flux itself:** change `flux_version` (ansible/roles/flux/defaults) and
run `bash run-site.sh`.

**Checking a change before pushing:**

```bash
kubectl kustomize kubernetes/apps    # renders what Flux would apply, before substitution
```

## DNS for apps

```bash
dig +short whoami.lab.example.com @192.168.50.241   # ask the cluster's DNS server (dns_ip)
dig axfr lab.example.com @192.168.50.241            # refused: listing the zone needs the key
kubectl -n dns logs deploy/external-dns --tail=30   # what it added or removed, and why
kubectl -n dns logs deploy/bind --tail=30           # updates it accepted or refused
kubectl -n dns get svc bind                         # EXTERNAL-IP should be your dns_ip
```

A new Ingress host appears within about a minute (ExternalDNS checks every
minute); a removed one disappears the same way. To see every record, list the
zone with the key, from the repo folder:

```bash
dig axfr lab.example.com @192.168.50.241 -y hmac-sha256:externaldns:$(cat .secrets/dns-tsig.secret)
```

The zone lives only in the BIND pod's memory and scratch disk. If the pod
restarts, the zone starts empty and ExternalDNS writes every record back
within a minute: git and the cluster's Ingress objects are the source of
truth, not the DNS server.

## Dashboard (Headlamp)

A web view of the whole cluster, with Flux's objects under the Flux entry in
the sidebar, at `http://headlamp.<apps_domain>` (a DNS name like the demo's;
see [setup.md](setup.md#10-names-for-your-apps)). Log in with a token that
expires after a day:

```bash
kubectl -n headlamp create token headlamp-admin --duration=24h
```

The token has full control (`kubernetes/apps/headlamp/admin.yaml`), but
changes to anything Flux manages are put back at its next pass: use it to
look, read logs and restart things, and change the desired state in git.

## Checks before merge (CI)

Flux deploys whatever reaches `main`, so every pull request and every push to
`main` runs `.github/workflows/validate.yml` first. None of it needs the cluster:

| Job | What it catches |
|---|---|
| Kubernetes manifests | Folders that do not build; a `${VAR}` that Ansible does not provide; fields that do not match the Kubernetes or CRD schema (typos like `replica:`); HelmReleases whose chart version or values do not render; Secrets that are not SOPS-encrypted |
| Ansible | `ansible-lint` with the strictest built-in profile (`production`), including a syntax check of every playbook |
| YAML style | `yamllint` on everything outside `ansible/` |
| Secret scan | `gitleaks` over every commit in history: keys, tokens and passwords in any file, even ones deleted later |

Run the same checks before pushing:

```bash
bash scripts/install-ci-tools.sh             # once: pinned tools into ~/.local/bin
bash scripts/validate-kubernetes.sh
(cd ansible && ansible-lint)                  # pip install ansible-lint
yamllint --strict .                           # pip install yamllint
gitleaks git --redact .
```

**Make the checks mandatory.** In GitHub: Settings > Rules > Rulesets > New
branch ruleset, target the default branch, and enable "Require a pull request
before merging" and "Require status checks to pass" with the four jobs above
(they appear in the list after the workflow has run once). Also turn on
Settings > Advanced Security > Secret Protection and push protection, which
blocks known token formats at `git push`, before CI even runs.

**Pinning.** Tool versions and their SHA-256 checksums are in
`scripts/install-ci-tools.sh`; GitHub actions are pinned to commit SHAs in
the workflow; the CRD schema catalog to a commit in `validate-kubernetes.sh`.
Changing any of them is a deliberate, reviewable edit.

## Secrets

Kubernetes Secrets are committed encrypted with SOPS. Name the file
`<something>.sops.yaml`, write it in plain text, then encrypt it in place:

```bash
export SOPS_AGE_KEY_FILE=$PWD/.secrets/age.agekey
sops -e -i kubernetes/apps/myapp/secret.sops.yaml    # encrypt (only data/stringData values)
sops kubernetes/apps/myapp/secret.sops.yaml          # edit: decrypts, opens $EDITOR, re-encrypts
sops -d kubernetes/apps/myapp/secret.sops.yaml       # print decrypted
```

**Never commit the file before encrypting it**: git history keeps the plain
text even after you fix it. `grep -rL ENC --include='*.sops.yaml' kubernetes` lists any
file that is not encrypted.

The demo app has an example (`kubernetes/apps/demo/secret.sops.yaml`); check
Flux decrypted it with
`kubectl -n demo get secret demo-secret -o jsonpath='{.data.message}' | base64 -d`.

The private key is `.secrets/age.agekey` on your machine, a copy in your
password manager, and the `sops-age` Secret in `flux-system` (put there by
Ansible). Lose all three and the encrypted files are unreadable.

## Networking: services and ingress

```bash
kubectl get svc -A                   # services and their cluster or external IPs
kubectl get ingress -A               # HTTP routes handled by Traefik
kubectl get endpointslices -n demo   # which pod IPs a service sends traffic to
kubectl port-forward -n demo svc/whoami 8080:80   # reach a service from your PC at localhost:8080
curl http://192.168.50.240/           # Traefik, through the floating IP (ingress_ip)
curl -H 'Host: whoami.lab.example.com' http://192.168.50.240/   # test name routing before DNS exists
```

The floating IP (MetalLB):

```bash
kubectl get svc -n traefik traefik               # EXTERNAL-IP should be your ingress_ip
kubectl get servicel2statuses -A                 # which node currently answers for each IP
kubectl get ipaddresspool,l2advertisement -n metallb-system
kubectl logs -n metallb-system -l app.kubernetes.io/component=speaker --tail=50
```

From your PC, `arp -a` (Windows) or `ip neigh` (Linux) shows which node's MAC
address the floating IP currently maps to. Watch it change during a failover.

A service with no endpoints means its selector matches no Ready pods: compare
the service's `selector` with the pods' labels (`kubectl get pods --show-labels`).

## Network policies

Kubernetes lets any pod talk to any other pod, the LAN and the internet until
a NetworkPolicy selects it. k3s enforces policies with its built-in
controller (nothing to install). Each namespace here has a `networkpolicy.yaml`
next to its app:

| Namespace | In | Out |
|---|---|---|
| `demo` | whoami: from Traefik on 8080 | DNS only |
| `headlamp` | from Traefik on 4466 | DNS, the API server (6443 on private addresses) |
| `traefik` | 8000 and 8443 from anywhere (the front door) | anything |
| `dns` | BIND: 53 from anywhere (your router) | anything |
| `flux-system` | Flux's own policies, from its install manifest | anything |
| `kube-system`, `metallb-system` | not restricted | anything |

Pods in the same namespace cannot reach each other either unless a policy
says so. Health checks still work: the kubelet calls from the pod's own node,
which k3s always lets in. Volumes still mount: the node mounts NFS, not the pod.

**Adding an app:** copy `kubernetes/apps/demo/networkpolicy.yaml` into the
app's folder, change the namespace, the pod labels and the container port
(not the Service port), and add rules for anything else the app must reach.
CI fails a namespace that has no default-deny policy.

Out to the internet, for an app that calls an outside API, without reaching
the LAN, the NAS or other pods (the server and nodes are on a private range too):

```yaml
egress:
  - to:
      - ipBlock:
          cidr: 0.0.0.0/0
          except: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16]
    ports:
      - {protocol: TCP, port: 443}
```

Check the policies hold (from the logger pod, which may only use DNS):

```bash
kubectl get networkpolicy -A
curl http://<ingress_ip>/                                            # whoami still answers through Traefik
kubectl -n demo exec deploy/logger -- nslookup whoami.demo.svc.cluster.local  # DNS allowed
kubectl -n demo exec deploy/logger -- wget -q -T 3 -O- http://whoami  # refused: same namespace, no policy
kubectl -n demo exec deploy/logger -- wget -q -T 3 -O- http://headlamp.headlamp  # refused
kubectl -n demo exec deploy/logger -- sh -c 'nc -w 3 <nfs_server> 2049 </dev/null && echo open'  # no 'open': no NAS from pods
kubectl -n demo exec deploy/logger -- wget -q -T 3 -O- http://example.com        # refused: no internet
```

k3s rejects a blocked connection, so it shows up as "Connection refused", the
same as a port nothing listens on. To find out whether a policy is the cause, list the namespace's
policies (`kubectl -n <ns> get networkpolicy -o yaml`) and compare their pod
selectors and ports with `kubectl -n <ns> get pods --show-labels` and the
containers' ports.

## Storage

```bash
kubectl get storageclass             # your NFS classes; one is (default)
kubectl get pvc -A                   # claims: should be Bound
kubectl get pv                       # the volumes behind them
kubectl describe pvc <name> -n <ns>  # why a claim is stuck in Pending
kubectl get pods -n kube-system -l app=csi-nfs-controller    # the NFS driver
kubectl logs -n kube-system deploy/csi-nfs-controller -c nfs # driver errors
```

Each volume is a folder on the NAS named `<namespace>-<claim>-<volume id>`.
Deleting a claim renames its folder to `archived-...` instead of erasing it;
clean those up on the NAS by hand when you are sure.

Check the NAS from any node:

```bash
showmount -e 192.168.50.10           # what is exported, and to whom
```

## The k3s services themselves

On the manager the service is `k3s`; on workers it is `k3s-agent`.

```bash
sudo systemctl status k3s            # or k3s-agent on a worker
sudo journalctl -u k3s -f            # live log
sudo journalctl -u k3s --since "1 hour ago" -p warning   # recent warnings and errors
sudo systemctl restart k3s           # restarts k3s; running pods keep running
k3s --version
cat /etc/rancher/k3s/config.yaml     # settings, managed by Ansible
sudo crictl ps                       # containers on this node, below Kubernetes
sudo crictl images                   # images cached on this node
```

`crictl` talks to containerd directly. It is useful when kubectl cannot reach
the API server, because it still shows what is running on the node.

## Node networking (VLAN and DHCP)

```bash
ip -4 addr; ip route                 # address and gateway
networkctl status                    # interfaces and DHCP leases
systemctl status net-watchdog.timer  # the DHCP watchdog, if turned on (see setup.md)
journalctl -t netplan-safe-apply -t net-watchdog   # network changes and rollbacks
```

## Maintenance

**Patching the OS.** `cd ansible && ansible-playbook upgrade.yml` does every node in turn:
drain, upgrade, reboot if needed, uncordon. The same by hand, for one worker:

```bash
kubectl drain worker1 --ignore-daemonsets --delete-emptydir-data
ssh ansible@192.168.50.21 'sudo apt update && sudo apt full-upgrade -y && sudo reboot'
kubectl uncordon worker1             # allow pods back once it is Ready
```

Patching the server briefly stops scheduling and kubectl (running pods are
unaffected), so do it when nothing is mid-deploy. `upgrade.yml` does it last.

**Upgrading k3s.** Set `k3s_version` in `inventory.yml` and run
`bash run-site.sh`. Upgrade one minor version at a time (1.37 to 1.38, not
1.37 to 1.39). Releases: https://github.com/k3s-io/k3s/releases

**Re-applying all configuration.** `bash run-site.sh` is safe to run at any
time; it only changes what has drifted and never reboots. It covers the
machines, k3s and Flux; Flux keeps everything in `kubernetes/` in sync by
itself.

**Backing up the cluster state.** With one server, k3s keeps everything
Kubernetes knows in a SQLite database, and the join token protects it. Back up
both. App data lives on the NAS, so back that up separately.

```bash
sudo systemctl stop k3s
sudo tar czf /root/k3s-backup-$(date +%F).tgz \
  /var/lib/rancher/k3s/server/db /var/lib/rancher/k3s/server/token
sudo systemctl start k3s
```

Copy the archive off the node; it contains secrets, so keep it out of git.

With Flux, the git repository is itself a backup of everything it deploys:
a rebuilt cluster (bootstrap, `run-site.sh`) redeploys all of it, as long as
you still have the age key. What git cannot restore is app data on the NAS.

## When something is wrong

| Symptom | Look at |
|---|---|
| `kubectl` hangs or is refused | Is the server up? `systemctl status k3s` on it |
| A node is NotReady | `systemctl status k3s-agent` and `journalctl -u k3s-agent` on that node; can it ping its gateway? |
| Pods stuck Pending | `kubectl describe pod`: resources, or an unbound volume |
| Volume will not mount | `showmount -e <nas>` from the node; NAS NFS permissions ([setup.md](setup.md#6-prepare-the-nas)); csi-nfs-controller logs |
| Site not reachable | Does the name resolve to `ingress_ip` (`nslookup app.lab.example.com`)? Does `curl http://<ingress_ip>/` answer? Then `kubectl get ingress,svc,endpointslices -n <ns>` and `kubectl logs -n traefik deploy/traefik` |
| An app fails after adding it (Traefik returns 502 Bad Gateway) | Its NetworkPolicies: does `allow-from-traefik` select the pod's labels and its container port? Does it need egress the policies do not allow? ([Network policies](#network-policies)) |
| Traefik has no EXTERNAL-IP (pending) | `kubectl get ipaddresspool -n metallb-system`; is `ingress_ip` inside `lb_address_pool`? MetalLB controller logs |
| Node lost its address | Console in; `journalctl -t netplan-safe-apply`; check its DHCP reservation in the router |
| A change you pushed has not appeared | `flux get kustomizations`: is it at your latest commit, or failing? `flux reconcile kustomization flux-system --with-source` to sync now |
| A HelmRelease is not Ready | `flux get helmreleases -A`, then `kubectl describe helmrelease <name> -n <ns>`; `flux logs --kind=HelmRelease` |
| A manual change keeps reverting | Expected: Flux owns that object. Change it in git, or `flux suspend` the layer while you experiment |
