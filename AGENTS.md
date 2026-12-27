# secure-ai-gateway — agent context

Governed, observable, and network-isolated LLM platform on top of secure-k8s-lab k3d cluster with LiteLLM proxy, Arize Phoenix tracing, and Cilium policies. Runs on: k3d + ArgoCD (local macOS Colima) and homelab bare-metal k3s.

## Commands

- `make lint` — run helm lint + kubeconform across charts and Applications (quick/safe, same as CI)
- `make kyverno-test` — run Kyverno policy tests against good/bad fixtures
- `make secrets-scan` — run gitleaks over working tree and history
- `make build-images` — build local Ollama, MCP server, and agent images and import into k3d
- `make sealing-key-install` — load BYO sealing key from `~/.config/secure-ai-gateway/` into cluster
- `make apps-status` — check ArgoCD sync and health status for AI Applications
- `make gateway-test` — end-to-end gateway checks (auth, team scoping, provider fallback, budget)
- `make gateway-scenarios` — live guardrail-bypass, rate-limit, failover and leaked-key scenarios, tagged for review in the LiteLLM UI (cloud profile only)
- `make dns-mcp-test` — unit tests for `images/dns-mcp` against a fake Blocky API (same as CI)
- `make guardrails-test` — offline proof that every LiteLLM guardrail fires (no cluster or keys, same as CI)
- `make mcp-users` — provision Keycloak `homelab` realm demo users & test clients into `~/.config/secure-ai-gateway/mcp-oidc.env` (mode 600)
- `make verify-ai-netpol` — verify 7 network isolation paths (blocked vs reachable)
- `make traces-ui` — port-forward Arize Phoenix tracing UI to <http://localhost:6006>
- `make gateway-ui` — port-forward LiteLLM UI to <http://localhost:4000/ui> (admin master key required)
- `make wire-lab-cloud` — wire the cloud profile (provider APIs only) into secure-k8s-lab instead of `wire-lab`
- `PROFILE=cloud make gateway-test` / `PROFILE=cloud make verify-ai-netpol` — the same checks against the cloud profile
- `make gateway-key` — virtual key for an off-cluster client (default `team-security`) into `~/.config/secure-ai-gateway/<alias>.env`, never printed

## Layout

- `charts/` — custom zone charts (`ai-gateway`, `ai-models`, `ai-observability`, `ai-agents`, `ai-identity`, `ai-mcp`)
- `gitops/` — child ArgoCD Application manifests (sync-waves -1 to 1)
- `gitops-cloud/` + `*/values-cloud.yaml` + `values/litellm-cloud.yaml` — cloud profile overlays (Anthropic, OpenAI, DeepSeek APIs; no Ollama)
- `images/` — Dockerfiles for Ollama (`qwen2.5:1.5b`), demo agent, MCP server, and `dns-mcp`
- `policies/kyverno/` — AI-specific admission policies (no SA token, no provider secrets in agents)
- `secrets/` — public sealing certificate and encrypted SealedSecrets (`sealed/`, opt-in `sealed-identity/` and `sealed-mcp/`)
- `values/` — upstream chart values for LiteLLM, Phoenix, Sealed Secrets
- `mac/` & `homelab/` — Hermes family chat deployment and test scripts

## How it works

- Agents in `ai-agents` hold virtual LiteLLM keys with strict budgets and rate limits; they have no provider keys or internet access.
- LiteLLM in `ai-gateway` acts as the single egress point, routing to external APIs (`api.anthropic.com`, `api.openai.com`) or fallback local Ollama in `ai-models`.
- CiliumNetworkPolicy enforces FQDN-based egress filtering for LiteLLM and default-deny for all `ai-*` namespaces.
- Every LLM invocation is logged to PostgreSQL, tracked for spend, and traced to Arize Phoenix.
- For person-authenticated MCP access, Keycloak (`ai-identity`) issues OIDC JWTs and agentgateway (`ai-mcp`) enforces per-tool realm roles and argument guardrails in front of `dns-mcp` (separate from LiteLLM `/mcp/`).

## Gotchas

- Colima needs at least 6 CPU / 10 GiB RAM to host the base lab plus LiteLLM, Phoenix, and local LLM.
- After Colima/k3s restart, CoreDNS defaults back to `8.8.8.8` (blocked on macOS); repatch CoreDNS upstream to Colima resolver (`192.168.5.1`).
- macOS bash 3.2 fails on empty array expansion under `set -u` (`214fd4d`); use `${arr[@]+"${arr[@]}"}`.
- LiteLLM config updates require recreating pods to re-register virtual keys (`158918e`).
- LiteLLM 1.115 uses the [vendored chart](charts/vendor/litellm/VENDORED.md) from `BerriAI/litellm` at `ef506e3adba5ac880e315514593d6fa479cfe146`. `scripts/lint.sh` renders the local chart with the Application's profile values.
- Sync `secure-ai-gateway` first. If `litellm` auto-synced the old chart with new values, run `argocd app terminate-op litellm`, wait for termination, then sync `litellm` against the updated source.
- The unified LiteLLM image runs as UID/GID `65532`. Keep `masterKey.secretKey: masterkey` for the existing SealedSecret.
- Upgrading from 1.106 adds `app.kubernetes.io/component=proxy` to the immutable Deployment selector. Recreate only `Deployment/litellm` once during upgrade and again during rollback. Follow the [backup and rollback runbook](README.md#upgrading-litellm-1106---1115-and-rollback).
- LiteLLM skips a guardrail with an invalid pattern name, starts anyway and still lists it in `/guardrails/list`; run `make guardrails-test` after any change to `guardrails` in `values/litellm.yaml`.
- Keep `turn_off_message_logging: true`: without it Phoenix stores the original text of requests a guardrail blocked.
- The MCP redaction hook (`mcp_redaction.py` in `values/litellm-bootstrap.yaml`) patches an internal function and refuses to start on any LiteLLM version but the pinned one. On an upgrade, review it, update its version check and rename its ConfigMap to the new content hash.
- Hermes model aliases must be applied with `--force` flag (`d856252`).
- Teams and the agent key are `teams` / `agentKey` in `charts/ai-gateway` values (ConfigMap `litellm-bootstrap-config`), not in `values/litellm-bootstrap.yaml`; a change there needs `make gateway-bootstrap` or the next LiteLLM sync.
- Helm replaces lists wholesale: a profile overlay that sets `model_list`, `fallbacks` or `teams` must repeat every entry.
- Model IDs must exist in the cost map bundled with the pinned LiteLLM image (`LITELLM_LOCAL_MODEL_COST_MAP=True`), or spend and budgets read zero.
- `agentgateway` exits at startup if Keycloak JWKS cannot be fetched (fail-closed by design). Its `${PUBLIC_HOST}` placeholders are expanded at runtime from Secret `public-endpoint`; never commit a real tailnet hostname.
- Keycloak imports the realm only when the `homelab` realm does not exist; later realm changes need `kcadm.sh` or a database reset. Seal identity secrets opt-in with `WITH_IDENTITY=1 PUBLIC_HOST=<host> make seal-secrets`.

## Related repos

- `secure-k8s-lab` — base cluster, Traefik ingress, Cilium CNI, and parent root ArgoCD app.
- `homelab-apps` — shares BYO sealing key and hosts the mini PC deployment of the AI gateway.
- `runtime-security` — provides Falco daemonset and runtime threat detection rules.

## Do not

- Do not commit unsealed API keys or private keys (`sealing.key` stays in `~/.config/secure-ai-gateway/`).
- Do not add direct internet egress to `ai-agents` or `ai-models` pods.
- Do not add a fallback to `local` in the cloud profile: a silent downgrade hides provider outages and revoked keys.
- Do not remove `automountServiceAccountToken: false` on agent pods (Kyverno audit violation).
