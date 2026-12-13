#!/bin/bash
# Builds or updates the cluster: network, OS baseline, k3s server, agents, NFS storage.
# Safe to rerun: only what has drifted is changed, and nothing reboots.
set -e
cd "$(dirname "$0")"
if [ ! -f inventory.yml ]; then
  echo "No inventory.yml yet. Create it from the example and fill in your machines and NAS:"
  echo "  cp inventory.example.yml inventory.yml"
  exit 1
fi
ansible-playbook site.yml "$@"
echo ""
echo "Done. Use the cluster with:  export KUBECONFIG=$PWD/kubeconfig && kubectl get nodes"
