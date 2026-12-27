# Upgrading LiteLLM (1.106 -> 1.115) and rollback

Use the homelab kubeconfig and an Argo CD CLI session pointed at that cluster.
Run the blocks in order in the same shell and stop on errors. Schedule a
maintenance window and pause gateway clients before the dump. Prisma
migrations run forward only. **Restoring the dump loses writes made after
the dump.** This database is outside the nightly homelab backup.

## 1. Back up and test the restore before merging

The archive contains LiteLLM data, including key records. Keep it outside Git
with owner-only permissions. Check that the Postgres PVC has space for a
second copy of the database during the restore test.

```bash
export KUBECONFIG="$HOME/.kube/homelab.yaml"
backup_dir="$HOME/.config/secure-ai-gateway/backups"
dump="$backup_dir/$(date -u +%Y%m%dT%H%M%SZ).dump"

litellm_pg() {
  kubectl -n ai-gateway exec -i statefulset/postgres -- "$@"
}

(
  set -e
  umask 077
  mkdir -p "$backup_dir"
  litellm_pg sh -ec '
    export PGPASSWORD="$POSTGRES_PASSWORD"
    pg_dump -Fc -U "$POSTGRES_USER" -d litellm
  ' </dev/null >"$dump.partial"
  test -s "$dump.partial"
  mv "$dump.partial" "$dump"
  ls -lh "$dump"
)
```

Save the printed path. Restore the archive into a scratch database in the
same Postgres, record its spend-log count, and drop it. Continue only after
the restore and cleanup succeed.

```bash
scratch="litellm_restore_$(date -u +%Y%m%d%H%M%S)_$$"
litellm_pg sh -ec '
  export PGPASSWORD="$POSTGRES_PASSWORD"
  scratch="$1"
  createdb -U "$POSTGRES_USER" --template=template0 "$scratch"
  cleanup() { dropdb -U "$POSTGRES_USER" "$scratch"; }
  trap cleanup EXIT
  pg_restore -U "$POSTGRES_USER" --exit-on-error -d "$scratch"
  psql -U "$POSTGRES_USER" -d "$scratch" -v ON_ERROR_STOP=1 \
    -Atc "SELECT count(*) FROM \"LiteLLM_SpendLogs\""
  trap - EXIT
  cleanup
' sh "$scratch" <"$dump"
```

## 2. Merge and recreate the Deployment once

Enter the upgrade PR number for the `homelab` branch.

```bash
printf 'Homelab upgrade PR number: '
IFS= read -r upgrade_pr
test "$(gh pr view "$upgrade_pr" --json baseRefName -q .baseRefName)" \
  = homelab && gh pr merge "$upgrade_pr" --squash

argocd app get secure-ai-gateway --refresh
argocd app sync secure-ai-gateway --timeout 300
kubectl -n argocd get application litellm \
  -o jsonpath='{.spec.sources[0]}{"\n"}'
argocd app get litellm --show-operation
```

Sync the parent first. Confirm the child now points to `charts/vendor/litellm`
on `homelab`. The [vendored chart](../charts/vendor/litellm/VENDORED.md) pins
the upstream commit and avoids a large Git fetch by Argo CD.

If the parent is already syncing, wait for it to apply the child source.
If LiteLLM started syncing the old chart with new values before the parent
updated the source, stop that stale operation. Run this block only in that
case, after confirming the new source.

```bash
argocd app terminate-op litellm
argocd app wait litellm --operation --timeout 300
argocd app wait ai-gateway --sync --health --timeout 300
argocd app sync litellm --prune --timeout 600
```

The child sync can fail because the chart adds `app.kubernetes.io/component=proxy`
to the existing Deployment's immutable selector. Confirm that error before
deleting the Deployment. If the migration hook failed, investigate before
proceeding. The deletion causes a few minutes of gateway downtime.

```bash
argocd app get ai-gateway --refresh
argocd app wait ai-gateway --sync --health --timeout 300
kubectl -n ai-gateway delete deployment litellm
argocd app sync litellm --prune --timeout 600
argocd app wait litellm --sync --health --operation --timeout 600
kubectl -n ai-gateway rollout status deployment/litellm --timeout=5m
kubectl -n ai-gateway get deployment litellm \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
PROFILE=cloud make gateway-test
PROFILE=cloud make verify-ai-netpol
```

If auto-sync starts the retry first, continue at `argocd app wait`. Check the
Argo operation for successful `litellm-migrations` PreSync and
`litellm-bootstrap` PostSync hooks. If the bootstrap ran before the
`ai-gateway` ConfigMap was synced and the team is missing `fable`, run
`make gateway-bootstrap` after `ai-gateway` is synced and healthy. Wait
for the PostSync hook to finish and rerun the cloud gateway test.
Confirm the image is v1.115.0 with its configured digest, an existing key
works, spend history is visible, and a new call produces a Phoenix trace
and Prometheus metrics. Resume gateway clients after those checks pass.

## 3. Roll back to 1.106

Keep gateway clients paused. Pause LiteLLM reconciliation so the
app-of-apps cannot restart the proxy by restoring auto-sync. If Argo shows
a running operation, run `argocd app terminate-op litellm` and wait for it
to finish before scaling down. Confirm there are no active gateway,
migration, or bootstrap pods before restoring the database.

```bash
kubectl -n argocd annotate application litellm \
  argocd.argoproj.io/skip-reconcile=true --overwrite
argocd app get litellm --show-operation
```

If the Deployment still exists, scale it down and wait for its pods to stop.

```bash
kubectl -n ai-gateway scale deployment litellm --replicas=0
kubectl -n ai-gateway rollout status deployment/litellm --timeout=5m
```

Check for active pods and Jobs with `kubectl -n ai-gateway get pods,jobs`
even if the Deployment was already absent.

Use the verified pre-upgrade archive path in `dump`. `pg_restore --create`
connects to the maintenance database, then targets the archive's original
database, `litellm`. Together with `--clean` it drops and recreates that
database, removing objects added by the upgrade. Keep reconciliation
paused if the restore fails.

```bash
test -s "$dump" && litellm_pg sh -ec '
  export PGPASSWORD="$POSTGRES_PASSWORD"
  pg_restore -U "$POSTGRES_USER" -d postgres --create \
    --clean --if-exists --exit-on-error
' <"$dump"
```

Revert the upgrade PR on `homelab` and merge its revert PR.

```bash
gh pr revert "$upgrade_pr"
printf 'Homelab revert PR number: '
IFS= read -r revert_pr
test "$(gh pr view "$revert_pr" --json baseRefName -q .baseRefName)" \
  = homelab && gh pr merge "$revert_pr" --squash

argocd app get secure-ai-gateway --refresh
argocd app sync secure-ai-gateway --timeout 300
kubectl -n argocd get application litellm \
  -o jsonpath='{.spec.sources[0]}{"\n"}'
```

Wait until the parent applies `litellm-helm 1.106.2` to the child
Application. Recreate the Deployment with its original selector and resume
auto-sync by removing the pause annotation.

```bash
argocd app get ai-gateway --refresh
argocd app wait ai-gateway --sync --health --timeout 300
kubectl -n ai-gateway delete deployment litellm --ignore-not-found
kubectl -n argocd annotate application litellm \
  argocd.argoproj.io/skip-reconcile-
argocd app get litellm --refresh
argocd app wait litellm --sync --health --operation --timeout 600
kubectl -n ai-gateway rollout status deployment/litellm --timeout=5m
kubectl -n ai-gateway get deployment litellm \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

Confirm the image is v1.106.2. Run `make gateway-ui` in another terminal
with the same kubeconfig. Use the existing `teodor-test` key saved before
the upgrade and compare historical spend in the admin UI against the
pre-upgrade records. The request keeps the key out of curl's arguments.

```bash
(
  set +x
  . "$HOME/.config/secure-ai-gateway/teodor-test.env" || exit 1
  printf 'header = "Authorization: Bearer %s"\n' "$OPENAI_API_KEY" |
    curl -fsS --config - http://127.0.0.1:4000/v1/models -o /dev/null
)
```

Resume clients after the old key authenticates and the pre-upgrade spend
history is present.
