#!/usr/bin/env bash
# Installs the tools scripts/validate-kubernetes.sh and the secret scan need,
# at pinned versions, refusing any download whose SHA-256 does not match.
# Used by CI; works on any Linux x86_64 machine:
#   bash scripts/install-ci-tools.sh [install-dir]   (default: ~/.local/bin)
#
# To upgrade a tool: change its version and URL, download the file, take the
# checksum from the project's published checksums, and update the hash here.
set -euo pipefail
DEST=${1:-$HOME/.local/bin}
mkdir -p "$DEST"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# name  sha256  url  [binary inside the archive]
TOOLS=(
  "kustomize cb9e31198d3f63b44848bd0afc4c8efc56e6cfef9c93a4a39a211940e6decd61 https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.3/kustomize_v5.8.3_linux_amd64.tar.gz kustomize"
  "flux bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544 https://github.com/fluxcd/flux2/releases/download/v2.10.2/flux_2.10.2_linux_amd64.tar.gz flux"
  "kubeconform 9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883 https://github.com/yannh/kubeconform/releases/download/v0.8.0/kubeconform-linux-amd64.tar.gz kubeconform"
  "helm 6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656 https://get.helm.sh/helm-v4.3.3-linux-amd64.tar.gz linux-amd64/helm"
  "yq 6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9 https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_amd64"
  "gitleaks 551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz gitleaks"
)

for entry in "${TOOLS[@]}"; do
  read -r name sha url member <<< "$entry"
  file="$TMP/$name.download"
  curl -fsSL --retry 3 -o "$file" "$url"
  echo "$sha  $file" | sha256sum --check --quiet || { echo "Checksum mismatch for $name"; exit 1; }
  if [ -n "${member:-}" ]; then
    tar -xzf "$file" -C "$TMP" "$member"
    install -m 0755 "$TMP/$member" "$DEST/$name"
  else
    install -m 0755 "$file" "$DEST/$name"
  fi
  echo "installed $name"
done
