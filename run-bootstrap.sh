#!/bin/bash
# First-time setup of one fresh Ubuntu node.
# Connects once with the installer user and password, then installs
# ~/.ssh/ansible_key.pub for the ansible user. See docs/setup.md, step 7.

set -e
cd "$(dirname "$0")/ansible"

echo "=== Ansible Node Bootstrap ==="
read -p "Node name from inventory.yml (e.g., server1, worker1): " TARGET
read -p "Enter current DHCP IP address of the node: " DHCP_IP
read -p "Enter initial SSH username [ubuntu]: " SSH_USER
SSH_USER=${SSH_USER:-ubuntu}

echo ""
echo "Running Ansible Bootstrap for target: $TARGET at IP: $DHCP_IP"
echo "You will be prompted securely for the SSH connection / Sudo password by Ansible."
ansible-playbook bootstrap.yml -e "target_hostname=$TARGET current_ip=$DHCP_IP bootstrap_user=$SSH_USER" --ask-pass --ask-become-pass
