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

echo "==> kubeconform gitops*/ + bootstrap/ + secrets/sealed/ + policies/kyverno/"
kc gitops gitops-homelab gitops-cloud gitops-homelab-cloud bootstrap secrets/sealed policies/kyverno/*.yaml

# Read upstream chart locations, revisions and values from the Applications.
# Needs network + yq; LINT_UPSTREAM=0 skips it (offline pre-commit runs).
if [[ "${LINT_UPSTREAM:-1}" == "0" ]]; then
  echo "==> upstream charts: skipped (LINT_UPSTREAM=0)"
  exit 0
fi
chart_cache=$(mktemp -d)
trap 'rm -rf -- "$chart_cache"' EXIT

for app in gitops/*.yaml gitops-homelab/*.yaml gitops-cloud/*.yaml gitops-homelab-cloud/*.yaml; do
  # Git charts use external SAG values. The in-repo charts are rendered above.
  src='.spec.sources[] | select(has("chart") or (has("path") and (.helm.valueFiles // [] | any_c(test("^\\$sag/")))))'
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
    args+=(--version "$version")
    if [[ "$repo" == http* ]]; then
      args+=(--repo "$repo")
    else
      chart="oci://$repo/$chart"
    fi
  else
    cache_key=$(printf '%s\n' "$repo" "$version" | git hash-object --stdin)
    git_dir="$chart_cache/$cache_key.git"
    checkout="$chart_cache/$cache_key"
    if [[ ! -d "$git_dir" ]]; then
      git init --quiet --bare "$git_dir"
      git --git-dir="$git_dir" fetch --quiet --depth=1 --no-tags "$repo" "$version"
      mkdir "$checkout"
    fi
    chart="$checkout/$chart_path"
    if [[ ! -f "$chart/Chart.yaml" ]]; then
      git --git-dir="$git_dir" archive FETCH_HEAD -- "$chart_path" | tar -xf - -C "$checkout"
    fi
  fi
  echo "==> kubeconform $release $version (from $app)"
  helm template "$release" "$chart" "${args[@]}" | kc -
done
