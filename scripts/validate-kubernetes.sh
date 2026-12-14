#!/usr/bin/env bash
# Offline checks for everything Flux deploys from kubernetes/. Needs no cluster.
# CI runs this on every pull request; run it locally before pushing:
#   bash scripts/validate-kubernetes.sh
# Requires: kustomize, flux, kubeconform, helm, yq (versions in .github/workflows/validate.yml)
#
# 1. Every Flux Kustomization path builds (kustomize build).
# 2. Every ${VAR} it uses is one Ansible provides (the cluster-settings ConfigMap).
# 3. The result matches the Kubernetes and CRD schemas (kubeconform, strict).
# 4. Every HelmRelease renders with its values, and the chart output is valid too.
# 5. Every Secret is SOPS-encrypted, and no plain-text Secret is committed.
# 6. Every namespace has a default-deny NetworkPolicy.
set -euo pipefail
cd "$(dirname "$0")/.."

# Kubernetes version to validate against: the k3s version the cluster runs.
K8S_VERSION=$(yq '.k3s_version' ansible/roles/k3s_defaults/defaults/main.yml | sed -E 's/^v?([0-9]+\.[0-9]+)\..*/\1.0/')
# Schemas for CRDs (Flux, MetalLB...), pinned to a commit so CI results only
# change when this line does. Catalog: https://github.com/datreeio/CRDs-catalog
CRD_CATALOG=https://raw.githubusercontent.com/datreeio/CRDs-catalog/d2e317b7e8745be8edec578f8fab731be1a4a345
KUBECONFORM=(kubeconform -strict -summary -output text
  -kubernetes-version "$K8S_VERSION"
  -schema-location default
  # No public schema exists for CustomResourceDefinition itself. CRDs come
  # from the chart vendors, and the API server validates them on install;
  # objects made from them (HelmRelease, IPAddressPool...) are still checked.
  -skip CustomResourceDefinition
  -schema-location "$CRD_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
failed=0
fail() { echo "FAIL: $*"; failed=1; }
section() { echo; echo "== $*"; }

# Dummy values for every key Ansible puts in cluster-settings. Only these are
# exported, so --strict fails on any variable Ansible does not provide.
section "Substitution variables (from ansible/roles/flux/templates/cluster-settings.yaml.j2)"
mapfile -t VARS < <(grep -oE '^  [A-Z_][A-Z0-9_]*:' ansible/roles/flux/templates/cluster-settings.yaml.j2 | tr -d ' :')
for v in "${VARS[@]}"; do export "$v=placeholder-$v"; done
export INGRESS_IP=192.0.2.10 LB_ADDRESS_POOL=192.0.2.10-192.0.2.20 DOMAIN=example.test DNS_IP=192.0.2.11 API_SERVER_IP=192.0.2.1
echo "${VARS[*]}"

# The Flux entry point plus every path its Kustomizations point at.
mapfile -t PATHS < <(echo ./kubernetes/flux; yq -N 'select(.apiVersion == "kustomize.toolkit.fluxcd.io/*") | .spec.path' kubernetes/flux/*.yaml)

for p in "${PATHS[@]}"; do
  name=$(echo "${p#./kubernetes/}" | tr / -)
  section "Build $p"
  if ! kustomize build "$p" > "$OUT/$name.raw.yaml"; then fail "kustomize build $p"; continue; fi
  if ! flux envsubst --strict < "$OUT/$name.raw.yaml" > "$OUT/$name.yaml"; then
    fail "$p uses a variable missing from cluster-settings"; continue
  fi
  # SOPS adds a top-level 'sops' block that is not part of the Secret schema;
  # Flux removes it when decrypting, so validate without it.
  yq 'del(.sops)' "$OUT/$name.yaml" > "$OUT/$name.schema.yaml"
  "${KUBECONFORM[@]}" "$OUT/$name.schema.yaml" || fail "schema validation of $p"
done

section "Helm charts"
for f in "$OUT"/*.schema.yaml; do cat "$f"; echo "---"; done > "$OUT/all.yaml"
mapfile -t RELEASES < <(yq -N 'select(.kind == "HelmRelease") | .metadata.namespace + "/" + .metadata.name' "$OUT/all.yaml")
for rel in "${RELEASES[@]}"; do
  ns=${rel%/*}; n=${rel#*/}
  q="select(.kind == \"HelmRelease\" and .metadata.name == \"$n\" and .metadata.namespace == \"$ns\")"
  chart=$(yq -N "$q | .spec.chart.spec.chart" "$OUT/all.yaml")
  version=$(yq -N "$q | .spec.chart.spec.version" "$OUT/all.yaml")
  repo=$(yq -N "$q | .spec.chart.spec.sourceRef.name" "$OUT/all.yaml")
  url=$(yq -N "select(.kind == \"HelmRepository\" and .metadata.name == \"$repo\") | .spec.url" "$OUT/all.yaml")
  yq -N "$q | .spec.values // {}" "$OUT/all.yaml" > "$OUT/values-$n.yaml"
  echo "-- $rel: $chart $version"
  if [ -z "$url" ]; then fail "$rel: no HelmRepository named $repo"; continue; fi
  if ! helm template "$n" "$chart" --repo "$url" --version "$version" -n "$ns" \
       -f "$OUT/values-$n.yaml" --include-crds > "$OUT/helm-$n.yaml"; then
    fail "$rel does not render"; continue
  fi
  "${KUBECONFORM[@]}" "$OUT/helm-$n.yaml" || fail "schema validation of $rel chart output"
done

section "Secrets are encrypted"
mapfile -t SOPS_FILES < <(find kubernetes -name '*.sops.yaml' | sort)
for f in "${SOPS_FILES[@]}"; do
  if [ "$(yq -N '.sops.mac // ""' "$f")" = "" ]; then fail "$f is not SOPS-encrypted"; continue; fi
  plain=$(yq -N '(.data // {}, .stringData // {}) | to_entries | .[] | select(.value | test("^ENC\[") | not) | .key' "$f")
  if [ -n "$plain" ]; then fail "$f has unencrypted values: $plain"; else echo "ok $f"; fi
done
# A Secret anywhere else would be committed in plain text.
while IFS= read -r f; do
  fail "$f contains a Secret but is not a *.sops.yaml file"
done < <(grep -rlE '^kind: Secret' kubernetes --include='*.yaml' | grep -v '\.sops\.yaml$' || true)

section "Every namespace has a default-deny policy"
# A namespace with no NetworkPolicy lets every pod in the cluster in. Each
# namespace defined here needs one that selects all its pods ({}) for Ingress
# and allows nothing; the allow rules go in separate policies next to it.
# Exempt, with the reason:
#   metallb-system  the speakers use the host network, which policies do not
#                   cover, and the controller's webhook is called by the API
#                   server from the node; isolating it is a separate job
NETPOL_EXEMPT=" metallb-system "
mapfile -t NAMESPACES < <(yq -N 'select(.kind == "Namespace") | .metadata.name' "$OUT/all.yaml" | sort -u)
for ns in "${NAMESPACES[@]}"; do
  if [[ "$NETPOL_EXEMPT" == *" $ns "* ]]; then echo "exempt $ns"; continue; fi
  deny=$(yq -N "select(.kind == \"NetworkPolicy\" and .metadata.namespace == \"$ns\"
    and (.spec.podSelector | length) == 0
    and (.spec.policyTypes // [] | contains([\"Ingress\"]))
    and (.spec.ingress // [] | length) == 0) | .metadata.name" "$OUT/all.yaml")
  if [ -z "$deny" ]; then fail "namespace $ns has no default-deny NetworkPolicy"; else echo "ok $ns ($deny)"; fi
done

echo
if [ "$failed" -ne 0 ]; then echo "Validation FAILED"; exit 1; fi
echo "All Kubernetes checks passed"
