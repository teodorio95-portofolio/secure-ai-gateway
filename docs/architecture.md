# Architecture & design decisions

## How it plugs into secure-k8s-lab

secure-k8s-lab's root app-of-apps gets one extra `Application`
([bootstrap/secure-k8s-lab/secure-ai-gateway.yaml](../bootstrap/secure-k8s-lab/secure-ai-gateway.yaml)),
which syncs [gitops/](../gitops/) from this repo. Every file there is a child
`Application`, so the whole AI stack is declarative and pruned/self-healed by
ArgoCD — the same cross-repo pattern as `runtime-security`.

## Four zones, four namespaces

| Namespace | Holds | May talk to |
|-----------|-------|-------------|
| `ai-agents` | demo agent, MCP server | LiteLLM port, MCP server |
| `ai-gateway` | LiteLLM, Postgres | Postgres, `ai-models`, `ai-observability`, FQDN allowlist |
| `ai-models` | Ollama | DNS only |
| `ai-observability` | Arize Phoenix | (ingress from the gateway only) |

Each zone is our own minimal chart that templates the namespace (Pod Security
`restricted`) **and** a default-deny NetworkPolicy. Explicit allows are added as
`CiliumNetworkPolicy` objects.

**Why the chart carries its own default-deny** even though secure-k8s-lab's
Kyverno policy `05` generates one: that policy uses `generateExisting: false`,
and ArgoCD sync waves between child Applications only order the *apply*, not
readiness. If a namespace is created before the generate policy exists, Kyverno
never backfills it. Shipping the deny with the chart removes that race; when
Kyverno's copy exists too, the two are identical in effect.

## Decisions taken in phase 0

### Tracing: Arize Phoenix instead of Langfuse

Langfuse v4 (chart 2.1.6) needs ClickHouse through an **alpha** operator
(`clickhouse.com/v1alpha1`) plus Keeper, SeaweedFS (S3), Valkey, Postgres, a web
and a worker pod — about 5.5–6 GiB of *requests* with the chart defaults, on top
of the existing lab. Phoenix is a single pod (SQLite on a PVC), has an official
chart, speaks OpenTelemetry natively and has a first-class LiteLLM callback
(`arize_phoenix`). It still shows model, tokens, cost and latency per call.

### Postgres: our own, not the LiteLLM chart's subchart

The official `litellm-helm` chart pulls Postgres from Bitnami's
**`bitnamilegacy`** images — archived builds that no longer receive patches. The
gateway's database instead runs the official `postgres` image in a minimal
StatefulSet, and LiteLLM uses it via `db.useExisting`.

### Secrets: Sealed Secrets with a bring-your-own sealing key

Sealed Secrets needs no external backend, which suits a laptop lab. The sealing
key pair is generated once and kept **outside the repo**
(`~/.config/secure-ai-gateway/`), then installed into each fresh cluster — so the
SealedSecrets committed here stay decryptable across `make down && make up`.
Forks re-seal with their own key.

How it's wired (phase 2):

- The controller runs in **`kube-system`** (`gitops/sealed-secrets.yaml`, wave
  -1): `kubeseal` finds `sealed-secrets-controller` there without flags, and
  Kyverno `05` doesn't drop a default-deny on it. The upstream chart is already
  non-root / read-only / drop-ALL; our values add limits and the pod-level
  `runAsNonRoot` that Kyverno `02` checks.
- **Automatic key renewal is off** (`keyrenewperiod: "0"`). With renewal on, the
  controller would mint a new key every 30 days; old keys would keep decrypting,
  but the cluster would drift from the "one key, kept outside git" model.
- Sealing is **offline** (`kubeseal --cert secrets/sealing-cert.pem`) with strict
  scope: a ciphertext only opens under its own name and namespace.
- The key is installed with `kubectl apply --server-side`, so the private key
  isn't duplicated into a `last-applied-configuration` annotation.
- `ai-secrets` is a plain directory Application over `secrets/sealed/` with
  `SkipDryRunOnMissingResource` and retry/backoff: child-app waves order the
  apply, not readiness, so the CRD or a namespace may arrive a few seconds later.
- `seal-secrets.sh` is idempotent, because rotating the Postgres password blindly
  would break the database already on the PVC. Values reach `kubectl` through a
  process substitution (never argv, never a file) and are never printed. Paid
  provider keys are opt-in (`WITH_PROVIDERS=1`), so a key that just happens to be
  exported in the shell is never sealed by accident.

### Model delivery: baked into the image

The model (`qwen2.5:1.5b`) is pulled at **image build time** on the host and baked
into a local Ollama image (`localhost/secure-ai-gateway/...`, imported into k3d).
The `ai-models` namespace therefore never needs internet egress. The trade-off
is disk: the image exists in Docker and again in the k3d node.

The upstream image is ~7 GB, 3.6 GB of it CUDA/JetPack libraries a CPU-only k3d
node never loads. The final build stage copies only the `ollama` binary and its
CPU libraries onto the same Ubuntu 24.04 base: **9 GB → 2.2 GB** with the model.

## Phase 3: the gateway

### Model aliases and failover

| Alias | Backend | Without a paid key |
|-------|---------|--------------------|
| `default` | `anthropic/claude-sonnet-5-5` | falls back to `cheap`, then `local` |
| `cheap` | `openai/gpt-6-luna` | falls back to `local` |
| `local` | `ollama_chat/qwen2.5:1.5b` in `ai-models` | always available |

Clients only ever see aliases, so swapping a provider is a config change, not a
client change. The `local` model is priced at an internal **chargeback rate**
($1 / $2 per million input / output tokens), so budgets, spend tracking and the
budget-exceeded path all work in a lab with zero paid keys.

### Teams, keys, budgets

Teams and the agent key are values of `charts/ai-gateway` (`teams`,
`agentKey`), rendered into the `litellm-bootstrap-config` ConfigMap; the Job's
script stays in `values/litellm-bootstrap.yaml` and reads both from one
projected volume. Splitting them lets a profile replace the team list without
copying the Job (Helm replaces lists wholesale). The ConfigMap is in a
different Application than the Job, so a team change applies on the next
LiteLLM sync or right away with `make gateway-bootstrap`.

The PostSync bootstrap Job (`values/litellm-bootstrap.yaml`) creates
`team-payments` (budget $5 / 30 days, all aliases) and `team-support` ($1, no
`default`), each with token and request rate limits, and registers the demo
agent's virtual key on `team-support` ($0.50, `cheap` + `local`). It looks each
object up before creating it, so every sync is safe to re-run, and it reuses
the proxy image (Python is already there — no extra image to pull or allow).

### Network cage (this phase's part)

| From | To | Why |
|------|----|-----|
| LiteLLM | Postgres :5432 | its database |
| LiteLLM | `ollama.ai-models` :11434 | the local model |
| LiteLLM | kube-dns :53 via Cilium's DNS proxy | needed for `toFQDNs` |
| LiteLLM | `api.anthropic.com`, `api.openai.com` :443 | paid providers, nothing else (cloud profile: + `api.deepseek.com`) |
| bootstrap Job | LiteLLM :4000 | admin API |
| Ollama | — | **no egress at all**, not even DNS |

The policies ship in `charts/ai-gateway` (wave 0), not in the LiteLLM app: the
chart's Prisma migrations Job is a **PreSync** hook, so it runs before anything
in the LiteLLM app's own sync phase and must already reach Postgres. LiteLLM
also tries to fetch its model cost map from GitHub at start-up;
`LITELLM_LOCAL_MODEL_COST_MAP=True` uses the copy bundled in the image instead.

### Things that bit (and the fix)

- The chart mounts writable `emptyDir`s for a read-only root FS **only in the
  Deployment**. The migrations Job crashed with "No usable temporary directory";
  a shared `/var/tmp` volume (Python's second candidate) fixes both pods without
  clashing with the chart's own `/tmp` mount.
- The migrations Job is OOMKilled at 1 GiB right after `prisma migrate deploy`
  succeeds; it gets 2 GiB.
- ArgoCD fetches the OCI chart from `ghcr.io` without a repository secret
  (checked on ArgoCD v3.4.4).

## Phase 8: cloud profile

The keyless default exists so the lab runs anywhere for free. The cloud
profile answers a different question: what the same platform looks like when
every model is a hosted, pay-per-use API.

| Concern | Default profile | Cloud profile |
|---------|-----------------|---------------|
| Models | Anthropic, OpenAI, in-cluster Ollama | Anthropic, OpenAI, DeepSeek API |
| Failover | paid → cheaper paid → `local` | provider → provider; all down = error |
| Gateway egress | Postgres, Ollama, Phoenix, 2 FQDNs | Postgres, Phoenix, 3 FQDNs |
| `ai-models` zone | deployed | not deployed |
| Teams | `payments` $5, `support` $1 | `payments`, `engineering`, `security` $3, `support` $1 |
| Cost ceiling | team budgets | team budgets + provider-side budget alerts |

Wiring follows the homelab overlay pattern: `gitops-cloud/` holds variants of
the three Applications that change (extra `values-cloud.yaml` files), and
`bootstrap/secure-k8s-lab/secure-ai-gateway-cloud.yaml` syncs `gitops/` minus
those three and `ai-models`. No fallback to a local model is deliberate: a
silent downgrade to a weaker model would hide a provider outage or a revoked
key behind plausible-looking answers.

DeepSeek goes through its API with an API key (`deepseek/` in LiteLLM), the
same key-per-provider model as the other two.

`team-security` exists for the red-team scans in
[ai-security-lab](https://github.com/teodorio95-portofolio/ai-security-lab):
`make gateway-key` gives it a key in a 0600 file outside the repo. See
[security-validation.md](security-validation.md).

## Phase 4: tracing and metrics

- **Phoenix as a second source of the `ai-observability` Application**, next to
  our chart: the zone's namespace and cage stay ours, the workload is upstream.
- **Auth on, secret sealed.** `createSecret: false` (a chart-generated random
  secret changes on every ArgoCD render) and every key listed under
  `auth.secret`, so each becomes a `secretKeyRef` — including
  `PHOENIX_DEFAULT_ADMIN_INITIAL_PASSWORD`, which otherwise defaults to `admin`.
- **LiteLLM → Phoenix auth** reuses `PHOENIX_ADMIN_SECRET`, Phoenix's system
  bearer token, sealed a second time for `ai-gateway` (the agent-key pattern).
  Trade-off: it is an admin credential; a scoped system API key would need a
  post-install step in the Phoenix UI/API, which breaks "declarative only".
- **Air-gapped Phoenix**: telemetry and external UI resources off, its own MCP
  server off, no egress allow at all.
- **Prometheus**: LiteLLM's `prometheus` callback exposes `litellm_*` series on
  the proxy's `/metrics/` (`/metrics` answers 307 to it — scrapers must follow
  redirects or use the trailing slash). Checked at runtime: ~160 `litellm_`
  lines after a few calls, no enterprise licence needed in 1.106.2. The lab has
  no Prometheus; the endpoint is there for one.
- **What a trace carries** (checked in Phoenix after `make agent-ask`):
  `litellm.team_alias`, `litellm.key_alias`, `llm.user`, model requested vs.
  served, prompt/completion tokens, cost, status, latency. No prompt or
  response text: `turn_off_message_logging` is on, because a trace otherwise
  keeps the original of a request that a guardrail blocked.

### Content guardrails

- **Built-in `litellm_content_filter`, not Presidio**: regex rules inside the
  proxy, no extra pods. Names and addresses in free text are not detected.
- **Block credentials, mask personal data.** Patterns that match ordinary
  numbers (credit card without a Luhn check, phone, any 40 characters) are left out.
- **IBAN uses our own per-country regex.** The built-in one masks any two letters,
  two digits and 11+ characters, such as the queue manager `QM01PRODPAYMENTS01`.
- **CNP is a small `custom_code` rule** with date, county and check digit validation.
  LiteLLM 1.115 does not run such a rule on MCP results or reliably on streams,
  so it covers requests and MCP arguments; an MCP result is checked when the
  client sends it to the model.
- **MCP arguments are removed from logs by our own hook.** LiteLLM 1.115 redacts
  messages but keeps MCP tool arguments in the trace and spend-log metadata,
  even for a refused call. The hook patches an internal function, because the
  public logging hook does not run on refusals, and stops startup on any other
  LiteLLM version.
- **A typo disables a guardrail silently** (`/guardrails/list` still shows it),
  so `make guardrails-test` exercises every rule against the real proxy.

## Phase 5: agent and tools

- **MCP over streamable HTTP**, `mcp` 2.3.0 (`MCPServer`; v2 renamed FastMCP),
  stateless JSON responses, read-only tools on fake data.
- **One key per agent**, sealed for its namespace; no provider keys, no
  ServiceAccount token, label `ai.role=agent` (what the gateway's ingress and
  the Kyverno policies select on).
- **Small-model reality**: `qwen2.5:1.5b` often answers with a *description*
  of the tool call. The agent therefore resolves ticket IDs through MCP before
  asking the model, and still offers the tools for models that call them.
- Images: digest-pinned `python:3.13.17-slim-trixie`, dependencies from
  `uv pip compile --generate-hashes --universal` installed with
  `--require-hashes`, uid 65532, read-only root FS.

### MCP access with OIDC identity (`ai-identity` + `ai-mcp`)

- **agentgateway alongside LiteLLM, not chained.** JWT/OIDC caller
  authentication is Enterprise in LiteLLM 1.115. agentgateway v1.8.1 (Apache 2.0)
  provides `mcpAuthentication`, per-tool `mcpAuthorization` (hiding denied tools
  from `tools/list`), `mcpGuardrails`, and JSON `frontendPolicies.accessLog`.
  LiteLLM `/mcp/` continues serving machine virtual keys; neither calls the other.
- **Fail-closed JWKS startup.** agentgateway fetches Keycloak signing keys from
  the in-cluster `keycloak` Service (`ai-identity:8080`) and exits if they cannot
  be fetched at startup. Existing tokens remain valid until expiry (with ~60 s
  clock leeway).
- **Dual argument validation and CEL `uint` check.** JSON integers arrive as
  `uint` in agentgateway's CEL engine, so `validMinutes` accepts `int` or `uint`
  in `1..15` with `size(a) == 1`. `dns-mcp` repeats the same check, serializes
  writes, refuses overlapping pauses, and pins Blocky groups to `pro,supplemental`.
- **Isolated identity store and path-restricted exposure.** Keycloak 26.8.4 uses
  its own Postgres in `ai-identity` (separate from LiteLLM's DB). Tailscale Serve
  exposes only `/realms/homelab` and `/resources` on port 8444 (keeping admin
  paths at 404) and `/mcp` on port 8445; `agentgateway` disables `adminAddr` and
  exposes only port 3000 on its Service.
- **Separate SealedSecret directories.** `secrets/sealed-identity/` and
  `secrets/sealed-mcp/` are synced only by the `ai-identity` (wave 0) and
  `ai-mcp` (wave 1) Applications so clusters without them never apply those secrets.

## Phase 6: guardrails

| Policy (Audit) | Rule |
|----------------|------|
| `ai-agent-secrets-allowlist` | `ai.role=agent` pods may reference only `agent-virtual-key` (env, envFrom, volumes) — an allowlist, so a new secret is denied by default |
| `ai-agent-no-sa-token` | `ai.role=agent` pods set `automountServiceAccountToken: false` |
| `ai-allowed-registries` | `ai-*` images come from `ghcr.io/berriai`, `docker.io/arizephoenix`, official `postgres`, `curlimages/curl`, `localhost/secure-ai-gateway` |

`make kyverno-test` runs them against pass/fail/skip fixtures (also in CI).
`make verify-ai-netpol` proves seven network paths with throwaway curl pods
that carry the real workloads' labels, so the same Cilium policies apply.
DNS for the gateway and the agents is allowed **only** through Cilium's DNS
proxy (an L7 `dns` rule), which is what makes `toFQDNs` work; no Cilium config
change was needed (1.19.5 ships `enable-l7-proxy: true`).

## Pinned versions (verified 2026-10-22; Sealed Secrets re-checked 2026-10-23)

| Component | Version |
|-----------|---------|
| LiteLLM image (`ghcr.io/berriai/litellm-non_root`) | v1.106.2 |
| LiteLLM chart (`oci://ghcr.io/berriai/litellm-helm`) | 1.106.2 |
| Postgres (`postgres`) | 18.6-alpine3.24 |
| Arize Phoenix chart (`oci://registry-1.docker.io/arizephoenix/phoenix-helm`) | 12.0.24 |
| Arize Phoenix image | version-20.24.0-nonroot |
| Ollama (`ollama/ollama`) | 0.40.8 (runtime copied onto `ubuntu:24.04`) |
| Model | `qwen2.5:1.5b` |
| Sealed Secrets chart / controller | 2.20.0 / 0.40.0 |
| Kyverno CLI (matches the cluster's chart 3.8.1) | v1.18.1 |
| Python base (`python`) | 3.13.17-slim-trixie |
| `mcp` / `openai` (PyPI) | 2.3.0 / 3.36.1 |
| Keycloak (`quay.io/keycloak/keycloak`) | 26.8.4 |
| agentgateway (`cr.agentgateway.dev/agentgateway`) | v1.8.1 |
| `curlimages/curl` (netpol probes) | 8.23.0 |
| Trivy / markdownlint-cli2 (CI) | 0.75.0 / 0.23.3 |
