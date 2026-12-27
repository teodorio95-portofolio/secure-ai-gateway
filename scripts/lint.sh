#!/usr/bin/env bash
# Render every chart and validate it + the ArgoCD Applications against the
# Kubernetes / CRD JSON schemas. Same script runs locally (make lint) and in CI.
set -euo pipefail

K8S_VERSION="${K8S_VERSION:-1.30.4}"  # matches cluster/k3d-config.yaml in secure-k8s-lab
# CRD schemas (Application, CiliumNetworkPolicy, SealedSecret, ...) pinned to a
# known commit of the community catalog.
CRD_CATALOG="https://raw.githubusercontent.com/datreeio/CRDs-catalog/501527ab9c40c827144c8f45945b25a023e344ce"

kc() {
  kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" \
    -schema-location default \
    -schema-location "$CRD_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "$@"
}

for chart in charts/*/; do
  # Vendor is a container directory. Its charts need Application values.
  [[ "$chart" != charts/vendor/ ]] || continue
  echo "==> helm lint $chart"
  helm lint --strict "$chart"
  echo "==> kubeconform $chart"
  helm template "$(basename "$chart")" "$chart" | kc -
  # Overlays (values-homelab.yaml, values-cloud.yaml) render on top of values.yaml.
  for overlay in "$chart"values-*.yaml; do
    [[ -e "$overlay" ]] || continue
    echo "==> helm lint + kubeconform $chart with $(basename "$overlay")"
    helm lint --strict "$chart" -f "$overlay"
    helm template "$(basename "$chart")" "$chart" -f "$overlay" | kc -
  done
done

echo "==> kubeconform gitops*/ + bootstrap/ + secrets/sealed*/ + policies/kyverno/"
sealed_dirs=(secrets/sealed)
for d in secrets/sealed-identity secrets/sealed-mcp; do
  if [[ -d "$d" ]] && compgen -G "$d/*.yaml" >/dev/null; then
    sealed_dirs+=("$d")
  fi
done
kc gitops gitops-homelab gitops-cloud gitops-homelab-cloud bootstrap "${sealed_dirs[@]}" policies/kyverno/*.yaml

# Render vendored charts with the Application's values even in offline mode.
# Only remote Helm and OCI sources require network access.
for app in gitops/*.yaml gitops-homelab/*.yaml gitops-cloud/*.yaml gitops-homelab-cloud/*.yaml; do
  src='.spec.sources[] | select(has("chart") or (.path // "" | test("^charts/vendor/")))'
  repo=$(yq "$src | .repoURL" "$app")
  [[ -n "$repo" ]] || continue
  chart=$(yq "$src | .chart // \"\"" "$app")
  chart_path=$(yq "$src | .path // \"\"" "$app")
  version=$(yq "$src | .targetRevision" "$app")
  release=$(yq "$src | .helm.releaseName // .chart // \"\"" "$app")
  release=${release:-${chart_path##*/}}
  ns=$(yq '.spec.destination.namespace' "$app")
  args=(-n "$ns")
  value_files=$(yq "$src | .helm.valueFiles[]" "$app")
  while read -r vf; do
    [[ -n "$vf" ]] || continue
    args+=(-f "${vf#\$sag/}")
  done <<< "$value_files"
  if [[ -n "$chart" ]]; then
    [[ "${LINT_UPSTREAM:-1}" != "0" ]] || continue
    args+=(--version "$version")
    if [[ "$repo" == http* ]]; then
      args+=(--repo "$repo")
    else
      chart="oci://$repo/$chart"
    fi
  else
    chart="$chart_path"
    echo "==> helm lint $chart (from $app)"
    helm lint --strict "$chart" "${args[@]}"
  fi
  echo "==> kubeconform $release $version (from $app)"
  helm template "$release" "$chart" "${args[@]}" | kc -
done
