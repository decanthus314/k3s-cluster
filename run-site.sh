#!/bin/bash
# Builds or updates the machines and k3s, then hands over to Flux.
# Safe to rerun: only what has drifted is changed, and nothing reboots.
# Extra arguments go to ansible-playbook, e.g. --limit worker1 or --check.
set -e
cd "$(dirname "$0")/ansible"
if [ ! -f ../inventory.yml ]; then
  echo "No inventory.yml yet. Create it from the example and fill in your machines and NAS:"
  echo "  cp inventory.example.yml inventory.yml"
  exit 1
fi
ansible-playbook site.yml "$@"
echo ""
echo "Done. Use the cluster with:  export KUBECONFIG=$(dirname "$PWD")/kubeconfig && kubectl get nodes"
