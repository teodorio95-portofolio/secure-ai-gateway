# LiteLLM 1.115 + MCP gateway

Status: done (2026-12-24)
Branch: feat/litellm-1115-mcp-gateway   Base: main (then cherry-pick to `homelab`)

## Goal

LiteLLM runs v1.106.2 on the retired `litellm-helm` chart and the retired
`litellm-non_root` image (neither is published after v1.110.4). Move the
gateway to LiteLLM **v1.115.0** on the new upstream `litellm` chart (1.0.0,
monolith mode) and the single `ghcr.io/berriai/litellm` image, keeping every
existing behaviour (aliases, teams, keys, budgets, Phoenix + Prometheus,
network cage). Then route the demo agent's tool calls through LiteLLM's
**MCP gateway**, so the MCP server is registered, access-controlled per
key/team and visible in the LiteLLM UI, instead of being called directly.
Add a `fable` alias (`anthropic/claude-fable-5-2`), which the 1.115 cost map
prices, and move `deepseek` to the non-deprecated `deepseek/deepseek-flash`.

## Non-goals

- No change to Phoenix, Postgres (our StatefulSet), SealedSecrets or the
  sealing key.
- No new models besides `fable`; no change to team budgets.
- No Lens, Redis, HPA/KEDA or multi-component (non-monolith) layout.
- Default (keyless, Ollama) profile on local k3d: kept renderable and lint
  clean, not exercised live (local k3d is stopped by user decision).

## Design / decisions

- **Two phases, two PR pairs.** Phase A = chart/image upgrade + `fable` +
  `deepseek-flash` (T1, T2, T5a, T6a). Phase B = MCP cutover (T3, T4, T5b, T6b)
  only after Phase A is healthy on homelab. Separate rollback points.
- **Chart source.** Not published as OCI; ArgoCD git source
  `https://github.com/BerriAI/litellm.git`, `path: litellm/deploy/helm/litellm`
  (chart 1.0.0, appVersion 1.104.0, so `image.tag: v1.115.0` + `image.digest`
  are set explicitly), `targetRevision: ef506e3adba5ac880e315514593d6fa479cfe146` (the v1.115.0 commit, user decision). Values stay a second source
  (`ref: sag`). ArgoCD v3.4.4, project `default` allows the repo. Dropped:
  vendoring the chart (large, drifts). `scripts/lint.sh` must learn git chart
  sources, or CI silently stops rendering LiteLLM.
- **Explicit chart defaults:** `monolith.enabled: true`, `gateway.numWorkers: 1`,
  `gateway.hpa.enabled: false`, `serviceAccounts.gateway.automount: false`,
  `migrationJob.hooks.argocd.enabled: true` / `hooks.helm.enabled: false`,
  memory limits kept, restricted securityContext on gateway + migrationJob,
  emptyDir scratch mounts. Every rendered container must satisfy the
  secure-k8s-lab Kyverno audits (pinned tag, runAsNonRoot, limits).
- **Labels.** All Cilium policies (4 zones + `verify-ai-netpol.sh`) select
  `app.kubernetes.io/name: litellm`; the gateway pods and the migrations Job pod
  must keep it (the bootstrap pod keeps its own `litellm-bootstrap` label, which
  its Cilium rules already select) (`migrationJob.podLabels` if needed) or
  Postgres/Phoenix/agent paths break.
- **Deployment selector is immutable.** The new chart adds
  `app.kubernetes.io/component=proxy` to the selector, so the first sync needs a
  one-time delete of `Deployment/litellm` (a few minutes of gateway downtime,
  done by claude in T6a, never a permanent Replace/Force on the app). Same on
  rollback.
- **Names kept stable.** `fullnameOverride: litellm` keeps Service
  `litellm.ai-gateway:4000`, so agents, Cilium rules, scripts, the bootstrap
  Job and `make gateway-ui` keep working.
- **Master key** reuses Secret `litellm-masterkey` with
  `masterKey.secretKey: masterkey` (old field name).
- **Values migration** per upstream table: `db.*` → `database.writer.*`,
  `envVars` → `gateway.extraEnv` (+ `migrationJob.extraEnv` where needed),
  `proxy_config` → `gateway.config.proxy_config`, probes/securityContext/
  resources/serviceMonitor → `gateway.*`, `migrationJob.securityContext`
  set explicitly, emptyDir `/tmp` `/.cache` `/.npm` if `readOnlyRootFilesystem`.
  uid changes 65534 → 65532: check any fsGroup/runAsUser pins.
- **Bootstrap Job** (`values/litellm-bootstrap.yaml`, PostSync) keeps its
  logic; its image ref moves to `ghcr.io/berriai/litellm:v1.115.0@sha256:985c86ad…fc07`.
- **DB migration safety.** Prisma migrations are forward-only and the nightly
  homelab backup excludes this Postgres. Before merging Phase A to `homelab`:
  in-pod `pg_dump -Fc` of `litellm` to `~/.config/secure-ai-gateway/backups/`
  (not in git), checked non-empty and restorable into a scratch DB. Rollback
  order: pause `litellm` auto-sync → scale LiteLLM to 0 → `pg_restore --clean
  --if-exists` (or drop/recreate DB) → revert on `homelab` → delete Deployment
  → re-enable sync → verify an old key + spend. Writes after the dump are lost.
- **MCP gateway.** Register the MCP server in `gateway.config.proxy_config`
  (`mcp_servers`, streamable HTTP, `http://mcp-server.ai-agents.svc.cluster.local:8000/mcp`).
  Grant it to `team-support` / the `demo-agent` key via the bootstrap
  (key/team MCP permissions). The agent's `MCP_URL` points at
  `http://litellm.ai-gateway:4000/mcp/` with its virtual key. Network:
  allow LiteLLM → `mcp-server:8000` (ai-gateway egress + ai-agents ingress),
  then **remove** the direct agent → mcp-server path, so the gateway is the
  only way to the tools. Auth: `x-litellm-api-key: Bearer <key>` (verify the
  trailing slash). Permissions via `object_permission.mcp_servers` on
  `team-support` + `agentKey` (base and cloud values; bootstrap must send it on
  create and update). Other teams get no MCP servers. New agent image tag is
  built by `images.yml` and must exist in GHCR before the values reference it.
- **Out of scope but affected:** unmerged `feat/homelab-family-chat` uses the
  old `proxy_config` layout and will need a rebase after this lands.

## Acceptance criteria

- AC1: WHEN the homelab `litellm` Application syncs THE SYSTEM SHALL run
  `ghcr.io/berriai/litellm:v1.115.0` (digest-pinned) from chart `litellm`
  1.0.0, the Argo operation SHALL report the migrations hook succeeded and the
  pod SHALL be Ready.
- AC2: WHEN a client calls `litellm.ai-gateway:4000` THE SYSTEM SHALL serve
  the same aliases (`default`, `opus`, `haiku`, `cheap`, `deepseek`) plus
  `fable`, each answering 200 with the `teodor-test` key (team-engineering,
  key scope updated for `fable`), with the response's served model matching
  the alias's provider (not a fallback).
- AC3: WHEN the upgrade completes THE SYSTEM SHALL keep existing teams,
  virtual keys and spend history (keys created before the upgrade still
  authenticate; team list unchanged).
- AC4: WHEN a request completes THE SYSTEM SHALL record spend in LiteLLM and
  a trace in Phoenix, and expose Prometheus metrics as before.
- AC5: WHEN `make gateway-test PROFILE=cloud` and
  `make verify-ai-netpol PROFILE=cloud` run THE SYSTEM SHALL pass them with
  no new failures.
- AC6: WHEN `make agent-ask Q="…"` runs THE SYSTEM SHALL answer using MCP
  tools reached through LiteLLM's `/mcp` endpoint, and the LiteLLM UI SHALL
  list the MCP server and its tools.
- AC7a: IF a pod in `ai-agents` calls `mcp-server:8000` directly THEN THE
  SYSTEM SHALL drop it (verify-ai-netpol path).
- AC7b: IF a request to `/mcp/` has no or an invalid key THEN THE SYSTEM SHALL
  answer 401/403.
- AC7c: IF a valid key without MCP permission (e.g. `teodor-test`) lists or
  calls tools THEN THE SYSTEM SHALL return no `support-mcp` tools and refuse
  the call.
- AC8: IF the 1.115 sync fails THEN the documented rollback (revert + dump
  restore) SHALL bring back v1.106.2 with keys intact.
- AC9: `make lint`, `make kyverno-test` and CI SHALL pass on `main` and
  `homelab`; the default (Ollama) profile SHALL still render.

## Tasks

| id | task | covers | paths | verify | status |
|----|------|--------|-------|--------|--------|
| T1 | Phase A: LiteLLM → git chart `litellm` 1.0.0 + image v1.115.0 (values migration, explicit defaults, labels, migrationJob/bootstrap, uid 65532), `lint.sh` git-source support | AC1, AC3, AC4, AC9 | values/litellm.yaml, values/litellm-bootstrap.yaml, values/litellm-cloud.yaml, gitops/litellm.yaml, gitops-cloud/litellm.yaml, scripts/lint.sh (+ on homelab: values/litellm-homelab.yaml, gitops-homelab*/litellm.yaml) | `make lint`; `helm template` shows Service/Deployment `litellm`, port 4000, label `app.kubernetes.io/name: litellm` on gateway/migrations pods | verified |
| T2 | Phase A: `fable` alias, `deepseek` → `deepseek/deepseek-flash`, `fable` for payments/engineering, gateway-test check per alias with served-model assertion | AC2, AC5 | values/litellm-cloud.yaml, charts/ai-gateway/values-cloud.yaml, scripts/gateway-test.sh, README.md | `make lint`, `bash -n scripts/gateway-test.sh` | verified |
| T5a | Phase A docs: upgrade + rollback runbook, CLAUDE.md gotchas (chart source, uid, masterkey field, selector recreate) | AC8 | README.md, CLAUDE.md | markdownlint | verified |
| T8 | Phase A homelab overlays: on the `homelab` branch migrate `gitops-homelab*/litellm.yaml` and `values/litellm-homelab.yaml` to the new chart (after cherry-pick) | AC1, AC9 | gitops-homelab/litellm.yaml, gitops-homelab-cloud/litellm.yaml, values/litellm-homelab.yaml | `make lint` on homelab | todo |
| T6a | Phase A live (claude): pg_dump + restore test, merge, delete Deployment, sync, AC1–AC5 checks | AC1–AC5, AC8 | cluster | AC commands | verified |
| T7 | Phase A review fixes: runbook refreshes parent app + waits for ai-gateway before litellm sync; migrationJob gets LITELLM_LOCAL_MODEL_COST_MAP | AC1, AC2, AC8 | README.md, values/litellm.yaml | `make lint`, markdownlint | verified |
| T9 | Vendor the pinned litellm chart into `charts/vendor/litellm` (no huge git fetch in ArgoCD); gitops*/litellm.yaml point at it; runbook lesson (stale op, parent order); drop `recurse: false` in gitops/ai-policies.yaml | AC1, AC9 | charts/vendor/litellm/**, gitops*/litellm.yaml, gitops/ai-policies.yaml, scripts/lint.sh, README.md, CLAUDE.md | `make lint` | verified |
| T3 | Phase B: `mcp_servers` (support-mcp), `object_permission` for team-support + agentKey in base/cloud values + bootstrap create/update, agent MCP via gateway (header, FQDN URL), demo-agent tag bump in values + images.yml | AC6, AC7b, AC7c | values/litellm*.yaml, values/litellm-bootstrap.yaml, charts/ai-gateway/values*.yaml, charts/ai-agents/**, images/demo-agent/**, .github/workflows/images.yml | `make lint`, `python -m py_compile images/demo-agent/agent.py` | verified |
| T4 | Phase B: Cilium LiteLLM → mcp-server:8000 (both sides), drop agent → mcp-server direct, verify-ai-netpol paths | AC7a | charts/ai-gateway/templates/ciliumnetworkpolicy.yaml, charts/ai-gateway/values*.yaml, charts/ai-agents/templates/ciliumnetworkpolicy.yaml, charts/ai-agents/values*.yaml, scripts/verify-ai-netpol.sh | `make lint` | verified |
| T5b | Phase B docs: MCP gateway section in README | AC6 | README.md | markdownlint | verified |
| T10 | Phase B review fix: README diagram + security table show the gateway-only MCP path | AC6, AC7a | README.md | markdownlint | verified |
| T11 | Phase B review fix: demo-agent 0.2.0 in local values + Makefile | AC6 | charts/ai-agents/values.yaml, Makefile | `make lint` | verified |
| T6b | Phase B live (claude): image published, merge, sync, AC6–AC7 checks | AC6, AC7 | cluster | AC commands | verified |

## Open questions

- Resolved 2026-12-24 (user): chart pinned to commit SHA `ef506e3adba5ac880e315514593d6fa479cfe146`
  (v1.115.0); a few minutes of gateway downtime for the Deployment recreate is OK.

## Log

- 2026-12-24: Phase A live on homelab (#19/#20). ~17 min downtime: a stale auto-sync (old chart + new values) and ArgoCD's 90s git-fetch timeout on the BerriAI/litellm repo (raised by hand; T9 removes the fetch).
- 2026-12-24: chart vendored (#21/#22), ArgoCD timeout overrides reverted. Phase B live (#23/#24): agent tools only via LiteLLM `/mcp/` (support-mcp), verify-ai-netpol 10/10, no/invalid key 401, keys without MCP permission see no tools and calls fail. Note: LiteLLM 1.115 also lists a built-in `artifacts` MCP server.
