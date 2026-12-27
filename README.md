# secure-ai-gateway

> A **governed, observable and isolated LLM platform** on top of the
> [secure-k8s-lab](https://github.com/teodorio95-portofolio/secure-k8s-lab)
> cluster: every model call goes through one gateway that knows who is calling,
> what it costs and where it is allowed to go.

## The story this repo tells

> "Agents in this cluster can't reach the internet. Every LLM call goes through a
> gateway that enforces per-team keys, budgets and rate limits, is traced end to
> end, and a prompt-injected agent can't pivot anywhere."

## Status

Built phase by phase; each phase is reviewed before the next one starts.

| Phase | Scope | State |
|-------|-------|-------|
| 0 | Exploration, versions, plan | ✅ |
| 1 | Repo skeleton + GitOps wiring (namespaces + their cages) | ✅ |
| 2 | Secrets (Sealed Secrets, BYO sealing key) | ✅ |
| 3 | LiteLLM gateway + Postgres + bootstrap Job | ✅ |
| 4 | Tracing (Arize Phoenix) + Prometheus metrics | ✅ |
| 5 | Demo agent + MCP server | ✅ |
| 6 | Cilium FQDN egress + AI-specific Kyverno policies | ✅ |
| 7 | CI + docs | ✅ |
| 8 | Cloud profile: provider APIs only, declarative teams, red-team key | ✅ |
| 9 | Content guardrails, no prompt text in logs | ✅ |

## Architecture

```mermaid
flowchart LR
    subgraph agents["ai-agents — default-deny"]
        AG[demo agent]
        MCP[MCP server]
    end
    subgraph gw["ai-gateway — default-deny"]
        L[LiteLLM proxy<br/>keys · budgets · fallbacks]
        PG[(Postgres)]
    end
    subgraph models["ai-models — default-deny"]
        O[Ollama<br/>qwen2.5:1.5b baked in]
    end
    subgraph obs["ai-observability — default-deny"]
        P[Arize Phoenix]
    end
    AG -->|"chat and /mcp/ · virtual key"| L
    L -->|"Streamable HTTP /mcp"| MCP
    L --> PG
    L --> O
    L -->|traces| P
    L -->|"FQDN allowlist only"| EXT["api.anthropic.com<br/>api.openai.com"]
    AG --x|blocked| NET((internet))
```

## Wiring it into secure-k8s-lab

This repo is pulled into the lab exactly like `runtime-security`: one
`Application` in secure-k8s-lab points at [gitops/](gitops/), which holds this
repo's own child Applications (cross-repo app-of-apps).

```bash
make wire-lab            # copies bootstrap/secure-k8s-lab/secure-ai-gateway.yaml
                         # into ../secure-k8s-lab/apps/argocd-apps/
# commit + push in secure-k8s-lab — the root app syncs it
make apps-status         # sync/health of the AI Applications
make verify-namespaces   # every ai-* namespace: PSA restricted + default-deny
```

## Quick start (from a clean cluster)

Prerequisites: secure-k8s-lab's tooling (Colima/Docker, k3d, kubectl, helm) plus
`kubeseal` 0.40 and `openssl`. Give Colima **6 CPU / 10 GiB** — the base lab plus
LiteLLM, Phoenix and a 1.5B model need it.

```bash
# in secure-k8s-lab (already wired to this repo)
make up

# here
make build-images          # Ollama+model, MCP server, agent → k3d (≈3 GB, once)
make sealing-key-install   # your BYO sealing key → the SealedSecrets in git decrypt
make apps-status           # wait for everything Synced/Healthy (~5 min first time)

make gateway-test          # auth · team scope · provider fallback · budget
make agent-ask Q="What is the status of ticket TCK-1003?"
make verify-ai-netpol      # 7 network paths, each BLOCKED or REACHABLE as designed
make traces-ui             # http://localhost:6006 — every call above, traced (metadata only)
```

A fork runs `make sealing-key && make seal-secrets` once first and commits the
result: the ciphertext in this repo only opens with the author's key.

## On a real box (homelab)

The same stack also runs 24/7 on a headless mini PC (Ryzen 5 7640HS, 32 GB,
Debian 13 + k3s, managed over Tailscale) — see secure-k8s-lab's
[homelab runbook](https://github.com/teodorio95-portofolio/secure-k8s-lab/blob/homelab/homelab/README.md).
Only two Applications change, in [gitops-homelab/](gitops-homelab/): a bigger
local model (`qwen3.5:9b` on the Radeon 760M iGPU through Vulkan, requested from
the cluster's device plugin as `squat.ai/dri`, still PSA `restricted`;
[values-homelab.yaml](charts/ai-models/values-homelab.yaml))
and the gateway's `local` alias pointing at it
([litellm-homelab.yaml](values/litellm-homelab.yaml)). Everything else syncs
from `gitops/` unchanged.

```bash
# after `make homelab-up` in secure-k8s-lab
export KUBECONFIG=~/.kube/homelab.yaml
make sealing-key-install   # same BYO key → the same SealedSecrets decrypt
make homelab-images        # built ON the mini PC (amd64), imported into its k3s
make apps-status
```

On a real Linux node Falco captures syscalls, so the agent rules in
[docs/falco/](docs/falco/ai-agent-rules.yaml) actually fire there.

## Secrets

Secrets are [Sealed Secrets](https://github.com/bitnami/sealed-secrets)
sealed with a **bring-your-own key**: the private key lives in
`~/.config/secure-ai-gateway/`, the public cert and the ciphertext live in git,
and every fresh cluster gets the same key — so what's committed always decrypts.
The lab runs with **no paid API keys**; they are an opt-in extra.

```bash
make sealing-key           # once: key pair + secrets/sealing-cert.pem
make seal-secrets          # generate + seal; prints file names, never values
make sealing-key-install   # per cluster, right after `make up` in secure-k8s-lab
make verify-secrets        # every SealedSecret → UNSEALED / MISSING
```

Details, the secret inventory and rotation: [secrets/README.md](secrets/README.md).

## The gateway

[LiteLLM](https://github.com/BerriAI/litellm) is the only door to a model. Clients
call aliases — `default` (Anthropic), `cheap` (OpenAI), `local` (Ollama in the
cluster) — with a virtual key that belongs to a team with a budget and rate
limits. Paid aliases fall back to the next provider and finally to `local`, so
the lab works with **no paid API key at all**.

```bash
make build-images     # Ollama + qwen2.5:1.5b baked in → imported into k3d
make gateway-test     # auth, team scope, provider fallback, budget → PASS/FAIL
make gateway-ui       # http://localhost:4000/ui (admin: the master key)
```

Why it's built this way: [docs/architecture.md](docs/architecture.md#phase-3-the-gateway).

### Admin UI on the homelab

Always on, tailnet only: `/ui` on HTTPS port 4000 of the homelab's tailnet name
(`tailscale serve status` prints it). The UI is part of the LiteLLM pod; the only
extra process is a loopback `kubectl port-forward` on the host, published by
Tailscale Serve. The same port serves the API, which still requires a virtual key.
`make gateway-ui` remains as a fallback.

```bash
# On the homelab host (user lingering must be enabled), from this repo:
install -m 644 scripts/litellm-port-forward.service "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now litellm-port-forward.service
tailscale serve --bg --https=4000 http://127.0.0.1:14000
```

Remove only this route with `tailscale serve --https=4000 off` and
`systemctl --user disable --now litellm-port-forward.service`.

`values/litellm-cloud.yaml` on the `homelab` branch sets
`disable_env_credential_login: true`: the master key no longer signs in to the UI,
only database users do, by email.

⚠️ This database is outside the nightly backup. If it is lost, recreate the
admin through the API with the master key: `POST /user/new` with `user_email`,
`user_role: proxy_admin` and `auto_create_key: false` (it rejects `password`), then
`POST /user/update` with the returned `user_id` and a `password`. LiteLLM asks for
a new password at the first sign-in.

### Cloud profile (provider APIs only)

The default profile above is keyless by design. The **cloud profile** runs the
same platform with pay-per-use provider APIs only: no in-cluster model, no
fallback to one, no Ollama route in the gateway's cage.

| Alias | Provider | Falls back to |
|-------|----------|---------------|
| `default` | Anthropic API (Sonnet) | `deepseek`, then `cheap` |
| `opus` | Anthropic API (Opus) | none: picked on purpose |
| `haiku` | Anthropic API (Haiku) | none |
| `fable` | Anthropic API (`claude-fable-5-2`) | none |
| `cheap` | OpenAI API | `deepseek` |
| `deepseek` | DeepSeek API (`deepseek-flash`) | `cheap` |

DeepSeek is hosted in China and may use API data under its own terms.
Use synthetic lab data only.

Four fictional teams (`payments`, `engineering`, `support`, `security`) share a
$10 monthly ceiling, declared in
[charts/ai-gateway/values-cloud.yaml](charts/ai-gateway/values-cloud.yaml).

```bash
# provider keys from each console, with billing on; never committed in clear
WITH_PROVIDERS=1 ANTHROPIC_API_KEY=… OPENAI_API_KEY=… DEEPSEEK_API_KEY=… make seal-secrets
make wire-lab-cloud              # instead of wire-lab; commit + push in secure-k8s-lab
                                 # (homelab: make wire-lab-homelab-cloud)
PROFILE=cloud make gateway-test  # a few 16-token calls, a fraction of a cent
PROFILE=cloud make verify-ai-netpol
make gateway-key                 # team-security key for ai-security-lab → ~/.config/…
```

Commit and push `secrets/sealed/ai-gateway-llm-provider-keys.yaml` on the
branch the cluster reads (`main` for `gitops-cloud/`, `homelab` for
`gitops-homelab-cloud/`) before testing. Provider key environment variables
are read at pod startup. After the SealedSecret syncs, run
`make gateway-restart` (or `kubectl -n ai-gateway rollout restart deploy/litellm`)
and wait for the proxy to become ready. Repeat after rotating provider keys.

The cloud profile needs no `make build-images`: the MCP server and demo agent
are pulled from GHCR (`ghcr.io/teodorio95-portofolio/secure-ai-gateway/*`,
linux/amd64), published by `.github/workflows/images.yml` on every push that
touches `images/mcp-server` or `images/demo-agent`. Bump the tag in the
workflow matrix and in `charts/ai-agents/values-cloud.yaml` together.

After changing `teams` or `agentKey` in the gateway chart values, let the
`ai-gateway` Application sync its ConfigMap, then run `make gateway-bootstrap`.
A ConfigMap-only change does not trigger the LiteLLM PostSync Job.

When migrating an existing cloud profile to DeepSeek, reseal all three provider
keys as shown above and apply the updated team and agent configuration. Revoke
and recreate any scanner virtual keys scoped to the former provider alias.
`make gateway-key` keeps existing local env files, so remove the revoked
key’s env file before issuing a replacement.

Set a monthly budget alert in every provider console as well: the gateway caps
what goes through it, the provider caps the key itself. Security testing of the
platform: [docs/security-validation.md](docs/security-validation.md).

### Upgrading LiteLLM (1.106 -> 1.115) and rollback

Use the homelab kubeconfig and an Argo CD CLI session pointed at that cluster.
Run the blocks in order in the same shell and stop on errors. Schedule a
maintenance window and pause gateway clients before the dump. Prisma
migrations run forward only. **Restoring the dump loses writes made after
the dump.** This database is outside the nightly homelab backup.

#### 1. Back up and test the restore before merging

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

#### 2. Merge and recreate the Deployment once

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
on `homelab`. The [vendored chart](charts/vendor/litellm/VENDORED.md) pins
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

#### 3. Roll back to 1.106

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

## Agents, tools and traces

### MCP gateway

The demo agent uses its `demo-agent` virtual key for chat and tools. Cilium
allows the agent to reach LiteLLM and DNS. Only the LiteLLM proxy can reach
`mcp-server:8000`. The agent sends `x-litellm-api-key: Bearer <key>` to
`http://litellm.ai-gateway.svc.cluster.local:4000/mcp/`. LiteLLM forwards
Streamable HTTP requests to `http://mcp-server.ai-agents.svc.cluster.local:8000/mcp`.

Run `make gateway-ui` and open **MCP Servers** in the admin UI. Select
`support-mcp` to inspect `lookup_ticket` and `get_runbook`. On the aggregate
endpoint, LiteLLM prefixes tool names, for example `support-mcp_lookup_ticket`.
The agent discovers the names before calling the tools.

```bash
make agent-ask Q="Which runbook applies to TCK-1003?"
PROFILE=cloud make verify-ai-netpol
```

Expect a ticket lookup and the `refunds-pending` runbook. The network test
must block the agent's direct MCP connection and allow the proxy's.

#### Grant tool access

Only `team-support` and its `demo-agent` key have a grant. To grant another
team access, add the following field to its entry in `charts/ai-gateway/values.yaml`
and in the cloud overlay `values-cloud.yaml`. Grant the same field to each
authorized key through `/key/update` or `/key/generate`. The cloud overlay
replaces the full team list. Keys require an explicit grant even within
an authorized team.

```yaml
object_permission:
  mcp_servers: [support-mcp]
```

After the `ai-gateway` ConfigMap syncs, run `make gateway-bootstrap` and
check the `litellm-bootstrap` PostSync Job. It sends team and agent key
permissions on creation and update. Publish `demo-agent:0.2.0` to GHCR
before syncing the cloud agent.

#### Check MCP access with curl

Keep `make gateway-ui` running in another terminal. These requests use the
stateless MCP endpoint. An anonymous request and an invalid key must each
return HTTP 401 or 403.

```bash
mcp_url=http://127.0.0.1:4000/mcp/
list='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
mcp_post() {
  local body=$1
  shift
  curl -sS --max-time 30 "$mcp_url" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H 'MCP-Protocol-Version: 2025-11-25' \
    -d "$body" -w '\nHTTP %{http_code}\n' "$@"
}
mcp_post "$list"
mcp_post "$list" -H 'x-litellm-api-key: Bearer sk-invalid'
```

Use an existing virtual key without MCP permission, such as `teodor-test`.
The key is read from the local env file and passed to curl on stdin.

```bash
(
  set +x
  . "$HOME/.config/secure-ai-gateway/teodor-test.env" || exit 1
  restricted_post() {
    printf 'header = "x-litellm-api-key: Bearer %s"\n' "$OPENAI_API_KEY" |
      mcp_post "$1" --config -
  }
  restricted_post "$list"
  params='{"name":"support-mcp_lookup_ticket","arguments":{"ticket_id":"TCK-1003"}}'
  restricted_post "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":$params}"
)
```

Inspect the JSON or SSE `data:` payload even on HTTP 200. The list must
contain no `support-mcp` tools. The call must return an access error or
an MCP error result and never return the ticket.

Every call is traced to **Arize Phoenix** (team, key alias, model, tokens, cost,
latency, never the text) and counted on LiteLLM's Prometheus `/metrics`.

## MCP access with a person's identity

LiteLLM's `/mcp/` endpoint identifies an agent by virtual key (machine identity).
A second, separate MCP path identifies a **person** through Keycloak (OIDC with
PKCE), authorizes each tool from the person's realm role in agentgateway, and
logs every allowed and refused call with the caller's username and role. The
tools act on Blocky (the homelab DNS ad blocker), with one bounded, self-undoing
write (`pause_blocking`). Neither path calls the other.

```mermaid
flowchart LR
    user["Person + MCP client<br/>(tailnet)"] -->|"1. sign in (PKCE)"| kc["Keycloak<br/>ai-identity"]
    user -->|"2. MCP call + JWT"| agw["agentgateway<br/>ai-mcp"]
    agw -->|"JWKS (in-cluster)"| kc
    agw -->|"allowed calls only"| dns["dns-mcp<br/>ai-mcp"]
    dns -->|"status, query, pause, resume"| blocky["Blocky API<br/>dns-adblock"]
    agw -->|"stdout JSON"| logs["VictoriaLogs"]
```

### Tools and roles

Realm roles in the JWT control tool visibility and execution (default-deny). A
signed-in user with neither role sees no tools and every call is refused.

| Tool | Effect | `reader` | `operator` |
|------|--------|:--------:|:----------:|
| `blocking_status` | read Blocky blocking status | yes | yes |
| `check_domain` | read: query whether an ASCII domain is blocked | yes | yes |
| `pause_blocking(minutes)` | write: pause `pro` and `supplemental` lists for 1–15 min (`threats` stays on) | no | yes |
| `resume_blocking` | write: re-enable blocking immediately | no | yes |

`minutes` is checked twice: in agentgateway's `mcpGuardrails` CEL rule and again
in `dns-mcp`. Both reject missing values, booleans, strings, fractions, 0 and
values above 15. `dns-mcp` serializes writes and refuses a second pause while
one is already active.

### Connect Claude Code

Replace `homelab.example.test` with your tailnet hostname:

```bash
claude mcp add --transport http --client-id mcp-cli --callback-port 8765 \
  homelab-dns https://homelab.example.test:8445/mcp
```

### Setup order

1. Seal the identity and MCP secrets (writes `secrets/sealed-identity/` and
   `secrets/sealed-mcp/`; never commit or print the real hostname):

   ```bash
   WITH_IDENTITY=1 PUBLIC_HOST=homelab.example.test make seal-secrets
   ```

2. Commit and push the SealedSecret files from `secrets/sealed-identity/` and
   `secrets/sealed-mcp/` to the `homelab` branch before syncing.
3. Sync the `ai-identity` (wave 0) and `ai-mcp` (wave 1) ArgoCD Applications
   from `gitops-homelab-cloud/`. The waves order the Applications without waiting
   for Keycloak to become ready. If agentgateway cannot fetch the signing keys
   (JWKS) at startup, it exits. Kubernetes restarts it until Keycloak serves the keys.
4. Provision the demo users and confidential test clients in the `homelab` realm
   (writes `~/.config/secure-ai-gateway/mcp-oidc.env`, mode 600):

   ```bash
   make mcp-users
   ```

5. Install and start the two systemd user units on the homelab host:
   - `scripts/keycloak-port-forward.service` (`127.0.0.1:18444` → `svc/keycloak:8080` in `ai-identity`)
   - `scripts/agentgateway-port-forward.service` (`127.0.0.1:18445` → `svc/agentgateway:3000` in `ai-mcp`)
6. Publish both over Tailscale Serve on the tailnet only:
   - Port `8444`: mount **only** `/realms/homelab` and `/resources` to
     `http://127.0.0.1:18444` (never `/`, so Keycloak admin paths return 404).
   - Port `8445`: proxy to `http://127.0.0.1:18445`.

### Audit log in VictoriaLogs

agentgateway writes one JSON access log line per request to stdout with
`audit.username`, `audit.roles`, `audit.tool`, `audit.minutes` (`redacted` on
malformed arguments), `audit.decision` and `audit.reason` (`mcp.session.id` is
removed; tokens and headers are never logged). Query it in VictoriaLogs or
Grafana Explore:

```text
{namespace="ai-mcp", container="agentgateway"} "audit.tool":* | fields _time, audit.username, audit.roles, audit.tool, audit.minutes, audit.decision
```

### Verification output

<!-- BEGIN TEST-OUTPUT -->
```text
$ LIVE_PAUSE=1 make mcp-oidc-test
PASS  AC14 /admin/ returns 404
PASS  AC14 /realms/master returns 404
PASS  AC1 missing token returns 401
PASS  AC1 wrong audience returns 401
PASS  AC1 bad signature returns 401
PASS  AC1 wrong issuer (also bad signature) returns 401
PASS  AC1 no DNS calls
PASS  AC3 reader sees only read tools
PASS  AC7 no roles sees no tools
PASS  AC7 no roles denied blocking_status
PASS  AC7 no roles denied check_domain
PASS  AC7 no roles denied pause_blocking
PASS  AC7 no roles denied resume_blocking
PASS  AC7 no DNS calls
PASS  AC4 reader denied pause_blocking
PASS  AC4 reader denied resume_blocking
PASS  AC4 no DNS calls
PASS  AC4 blocking status unchanged
PASS  AC6 refused missing arguments
PASS  AC6 refused missing minutes
PASS  AC6 refused null
PASS  AC6 refused true
PASS  AC6 refused false
PASS  AC6 refused string
PASS  AC6 refused fraction
PASS  AC6 refused float
PASS  AC6 refused zero
PASS  AC6 refused negative
PASS  AC6 refused above limit
PASS  AC6 refused large integer
PASS  AC6 refused extra field
PASS  AC6 no DNS calls
PASS  AC1 expired token returns 401
PASS  AC1 expired token no DNS calls
PASS  AC5 no active pause
PASS  AC5 ad blocked before pause
PASS  AC5 operator pauses for one minute
PASS  AC5 only pro and supplemental paused
PASS  AC5 ad allowed during pause
PASS  AC5 second pause refused
PASS  AC5 ad blocked again within 90 seconds
PASS  AC5 blocking enabled on exit
PASS  AC8 allowed audit record
PASS  AC8 refused audit record
PASS  AC8 no token, secret or malformed marker
PASS  AC8 VictoriaLogs query
```
<!-- END TEST-OUTPUT -->

### Rollback

Remove `ai-identity.yaml` and `ai-mcp.yaml` from `gitops-homelab-cloud/` in git
(otherwise the parent Application recreates them; ArgoCD then prunes both
namespaces and the identity database), disable Tailscale Serve on ports `8444` and `8445`, stop the two
systemd user units, and revert the Blocky NetworkPolicy change in
`homelab-apps`. Nothing existing depends on the new components.

### Limits

- Expired tokens have about 60 s of clock leeway before agentgateway returns 401.
- An `operator` can chain another 1–15 min pause once the previous pause expires.
- Exposure uses loopback `kubectl port-forward` and one replica per workload (no HA).
- Keycloak imports the realm only when the `homelab` realm does not exist; later realm changes
  need `kcadm.sh` or a database reset.
- The `ai-identity` Postgres database is not in the nightly backup; recovery is
  re-importing the realm and re-running `make mcp-users`.

## Guardrails and what admins can see

LiteLLM checks the content of every request against rules in
[values/litellm.yaml](values/litellm.yaml). They run inside the proxy, apply to
every team and key, and a caller cannot switch them off.

| Action | What | Where |
|--------|------|-------|
| **Block** (400; an error event if the stream already started) | AWS access key IDs, temporary ones included; GitHub, GitLab, Slack, OpenAI, Anthropic and Gemini tokens; private key headers | requests, responses, MCP arguments and results |
| **Mask** | email addresses; IBANs without spaces, for Romania and the European countries listed in the values file | same |
| **Mask** | Romanian CNP, with date and check digit validated | requests and MCP arguments |

`make guardrails-test` starts the pinned LiteLLM version with this config and
fake providers and proves that every rule fires. It needs no cluster and no
keys, and CI runs it too. This matters because LiteLLM starts without a guardrail whose
pattern name has a typo, and still lists it as present.

### Demo: a refused secret and who sent it

With the gateway port-forwarded (`make gateway-ui`) and a key from
`ALIAS=teodor-test make gateway-key`:

```bash
(
  set +x
  . "$HOME/.config/secure-ai-gateway/teodor-test.env" || exit 1
  fake="AKIA$(printf '0%.0s' {1..16})"   # built here, not a real key
  printf 'header = "Authorization: Bearer %s"\n' "$OPENAI_API_KEY" |
    curl -sS --config - http://127.0.0.1:4000/v1/chat/completions \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"cheap\",\"messages\":[{\"role\":\"user\",\"content\":\"debug $fake\"}]}"
)
```

The answer is a 400 naming `aws_access_key`, and no provider is called. In the
LiteLLM UI, **Logs** shows the failed request with the key alias, the team and
the guardrail that refused it, but not the text.

### What a gateway admin sees

| Data | Visible here | In general |
|------|:---:|------------|
| Key alias, team, time, model, tokens, cost, status | yes | always |
| Client user agent, MCP tool called through the gateway | yes | when the client sends it / uses the gateway |
| Which guardrail refused or masked a request | yes | always |
| Prompt and response text | **no** | only if `store_prompts_in_spend_logs` or a tracing tool keeps it |
| Local files, shell commands, local MCP servers and skills | no | never, except what is sent to the model |

A record identifies a **key**, so it identifies a person only if each person
has their own. The `user` field in a request is set by the caller and proves
nothing. Phoenix shows no text because `turn_off_message_logging` is on;
without it, a secret refused by a guardrail would still be stored in the trace.
Traces written before this setting keep their text.

### What still belongs on the laptop

| Rule | Gateway | Local tooling |
|------|:---:|:---:|
| Secrets and personal data sent to a model | yes | optional first check |
| Budgets, models, MCP servers a team may use | yes | no |
| Dangerous commands, file access | no | yes |
| Local MCP servers and skills | no | yes |

Not caught: encoded or split secrets, passwords without a known shape, personal
data in free text, and prompt injection. A secret refused here has already
left the laptop and reached the gateway, so rotate it. Rules per team or per key need
LiteLLM Enterprise.

Rollback: revert the change in `values/litellm.yaml` and
`values/litellm-bootstrap.yaml`; ArgoCD restarts LiteLLM with the previous
config. No data or schema changes.

## What an attacker can and can't do

Assume the worst: a prompt injection in a ticket gets the agent to run whatever
the attacker wants.

| The attacker tries to… | What happens |
|------------------------|--------------|
| exfiltrate data to the internet | **Blocked** — agent egress is limited to LiteLLM and DNS (`verify-ai-netpol`) |
| call the MCP server directly | **Blocked** — only the LiteLLM proxy can reach `mcp-server:8000` (`verify-ai-netpol`) |
| use support tools with an ungranted key | **Denied** — LiteLLM filters discovery and rejects tool calls on `/mcp/` without the required grant |
| steal a provider API key | **Nothing to steal** — only the gateway holds them; Kyverno flags any agent pod that references another secret |
| call the Kubernetes API | **No token, no route** — `automountServiceAccountToken: false` (Kyverno-checked) and the API server is outside the cage |
| call the model directly, skipping the gateway | **Blocked** — Ollama accepts the LiteLLM pods only |
| burn money with the agent's key | **Capped** — the key's own budget, then the team's; RPM/TPM limits; every call traced |
| use a paid model the team isn't allowed | **403** — keys are scoped to aliases (`gateway-test`) |
| pivot through the gateway to any host | **Blocked** — LiteLLM's egress is an FQDN allowlist (`api.anthropic.com`, `api.openai.com`; plus `api.deepseek.com` in the cloud profile) |
| drop a shell in the agent | Contained by all of the above; Falco rules in [docs/falco/](docs/falco/ai-agent-rules.yaml) alert on it (see ⚠️) |

What it **can** do: spend the agent key's remaining budget on the models that
key allows, and read the two fake tools' data — by design, that's the agent's job.

## Platform concerns this covers

| Concern | How |
|---------|-----|
| Cost governance | per-team and per-key budgets, internal chargeback rate for the local model |
| Abuse / noisy neighbours | RPM/TPM limits per team and per key |
| Provider failover | `default` → `cheap` → `local` router fallbacks; cross-provider only in the cloud profile |
| Least privilege | virtual keys scoped to aliases; agents hold one key, no SA token |
| Network isolation | four default-deny zones, CiliumNetworkPolicies, FQDN egress allowlist |
| Data leakage | LiteLLM guardrails block credentials and mask email, IBAN and CNP; prompt text is not stored |
| Audit / observability | Phoenix traces per call, Prometheus metrics, LiteLLM spend logs |
| Secrets | Sealed Secrets with a BYO key; nothing in clear in git |
| Supply chain | images pinned by digest, hash-checked Python deps, registry allowlist (Kyverno), Trivy |
| Policy as code | Kyverno guardrails with `kyverno test` in CI |

## Repository layout

```text
secure-ai-gateway/
├── Makefile                     # lifecycle + verification targets
├── bootstrap/
│   └── secure-k8s-lab/
│       ├── secure-ai-gateway.yaml          # the one Application added to secure-k8s-lab
│       ├── secure-ai-gateway-homelab.yaml  # its homelab variant (gitops/ + gitops-homelab/)
│       ├── secure-ai-gateway-cloud.yaml    # cloud profile (gitops/ + gitops-cloud/)
│       └── secure-ai-gateway-homelab-cloud.yaml  # homelab + cloud (gitops/ + gitops-homelab-cloud/)
├── gitops-homelab/              # homelab overrides: ai-models + litellm (bigger model)
├── gitops-homelab-cloud/        # homelab, cloud profile: ai-gateway, ai-agents, litellm on `homelab`
├── gitops/                      # child ArgoCD Applications
│   ├── sealed-secrets.yaml      # controller in kube-system (wave -1)
│   ├── ai-gateway.yaml          # one per zone (wave 0)
│   ├── ai-models.yaml
│   ├── ai-observability.yaml
│   ├── ai-agents.yaml
│   ├── ai-policies.yaml         # AI Kyverno guardrails (wave -1)
│   ├── ai-secrets.yaml          # syncs secrets/sealed/
│   └── litellm.yaml             # the gateway (wave 1)
├── gitops-cloud/                # cloud-profile overrides of ai-gateway, ai-agents, litellm
├── charts/                      # our own minimal charts: each zone carries its cage
│   ├── ai-gateway/              # also the teams/agent key (values*.yaml `teams`)
│   ├── ai-models/
│   ├── ai-observability/
│   └── ai-agents/
├── values/                      # our values for upstream charts (Sealed Secrets, LiteLLM, Phoenix);
│                                # litellm-cloud.yaml = the cloud profile's aliases
├── images/                      # Dockerfiles for the MCP server, agent, Ollama+model
├── secrets/                     # public sealing cert + SealedSecrets (ciphertext only)
├── policies/kyverno/            # AI-specific guardrails (Audit) + kyverno tests
├── scripts/                     # lint.sh (same gate locally and in CI), seal-secrets.sh,
│                                # gateway-test.sh, verify-ai-netpol.sh, new-virtual-key.sh
├── tests/guardrails/            # offline proof that every LiteLLM guardrail fires
├── .github/workflows/           # CI: helm lint + kubeconform, guardrails, gitleaks, kyverno test, Trivy, markdownlint
└── docs/
    ├── architecture.md          # design decisions and trade-offs
    ├── security-validation.md   # what is tested, by what, against which profile
    └── falco/                   # AI-agent rules for runtime-security's Falco
```

## ⚠️ Notes

- **Laptop-sized.** The local model is `qwen2.5:1.5b` on CPU: answers take
  seconds, and it often *describes* a tool call instead of making one, so the
  agent looks tickets up through MCP before asking it. A paid model (opt-in key)
  uses the tools directly.
- **Falco on Colima + k3d** loads the rules but captures no syscalls (see
  runtime-security); the agent rules are for a real Linux node.
- Kyverno runs in **Audit**, like the rest of secure-k8s-lab: violations show up
  in `kubectl get policyreport -A`, they don't block admission.
- Phoenix's UI is only reachable through `make traces-ui`; the initial admin
  password is random and sealed, not `admin`.
