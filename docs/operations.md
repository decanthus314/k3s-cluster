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
```

What healthy looks like: every node `Ready`, and the grep shows only the
header line. `kubectl top` needs metrics-server, which k3s includes.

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

Changing and restarting workloads:

```bash
kubectl apply -f apps/demo/demo.yaml           # create or update from a file
kubectl scale deploy/whoami -n demo --replicas=5
kubectl rollout restart deploy/whoami -n demo  # replace pods one by one
kubectl rollout status deploy/whoami -n demo   # wait for it to finish
kubectl rollout undo deploy/whoami -n demo     # back to the previous version
kubectl delete -f apps/demo/demo.yaml          # remove everything in the file
```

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
kubectl get svc -n kube-system traefik           # EXTERNAL-IP should be your ingress_ip
kubectl get servicel2statuses -A                 # which node currently answers for each IP
kubectl get ipaddresspool,l2advertisement -n metallb-system
kubectl logs -n metallb-system -l app.kubernetes.io/component=speaker --tail=50
```

From your PC, `arp -a` (Windows) or `ip neigh` (Linux) shows which node's MAC
address the floating IP currently maps to. Watch it change during a failover.

A service with no endpoints means its selector matches no Ready pods: compare
the service's `selector` with the pods' labels (`kubectl get pods --show-labels`).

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

**Patching the OS.** `ansible-playbook upgrade.yml` does every node in turn:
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
time; it only changes what has drifted and never reboots.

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

## When something is wrong

| Symptom | Look at |
|---|---|
| `kubectl` hangs or is refused | Is the server up? `systemctl status k3s` on it |
| A node is NotReady | `systemctl status k3s-agent` and `journalctl -u k3s-agent` on that node; can it ping its gateway? |
| Pods stuck Pending | `kubectl describe pod`: resources, or an unbound volume |
| Volume will not mount | `showmount -e <nas>` from the node; NAS NFS permissions ([setup.md](setup.md#6-prepare-the-nas)); csi-nfs-controller logs |
| Site not reachable | Does the name resolve to `ingress_ip` (`nslookup app.lab.example.com`)? Does `curl http://<ingress_ip>/` answer? Then `kubectl get ingress,svc,endpointslices -n <ns>` and `kubectl logs -n kube-system deploy/traefik` |
| Traefik has no EXTERNAL-IP (pending) | `kubectl get ipaddresspool -n metallb-system`; is `ingress_ip` inside `lb_address_pool`? MetalLB controller logs |
| Node lost its address | Console in; `journalctl -t netplan-safe-apply`; check its DHCP reservation in the router |
