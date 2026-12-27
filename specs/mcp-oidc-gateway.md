# MCP access with OIDC identity and per-role tools

Status: done (approved by the user, 2026-12-27)
Branch: feat/mcp-oidc-gateway   Base: main (then cherry-pick to `homelab`)

## Goal

Today an MCP caller is identified by a LiteLLM virtual key: the gateway knows
which key was used, not which person. Add an MCP entry point where a person
signs in through Keycloak (OIDC), agentgateway validates the token and decides
per tool from the person's role, and every decision, including denials, is
logged with the person's identity. The tools act on a real homelab service
(the Blocky DNS ad blocker), with one state-changing tool that undoes itself.
The outcome is a public, repeatable demo: the same request is allowed for one
role, refused for another, and the log proves both.

## Non-goals

- No change to LiteLLM, its `/mcp/` route, virtual keys or the demo agent.
- No SSO for LiteLLM, Grafana, ArgoCD or any other existing UI.
- No red teaming in CI, PII redaction, OPA or agent sandboxing (later projects).
- No public or LAN exposure: tailnet only.
- No tool that can disable the `threats` blocklist or edit Blocky's config.
- No live run of this on local k3d; the charts stay renderable and lint clean.

## Measured on the homelab (2026-12-27, read-only)

| what | value |
|------|-------|
| Node | 12 CPU, 30.2 GiB RAM, CPU use 3% |
| Memory available, local model idle | 16.3 GiB |
| Local model when loaded (`homelab-apps/specs/local-llm.md`) | ~12.8 GB GTT, not charged to the pod |
| Left with the model loaded (calculated, not measured) | ~4 GiB |
| Floor already set by the local-llm spec | > 2 GiB available |
| Memory budget for everything in this spec | **1.5 GiB of limits in total** (experiment, see T1) |
| Disk free | 454 GiB |

Keycloak and agentgateway have not been measured on this node; T1 does that.
Upstream recommends 2 GB for a small production Keycloak, so 1.5 GiB in total
may not hold. Starting split: Keycloak 896 MiB, Postgres 256, agentgateway
256, dns-mcp 128. If T1 fails with it, stop and return to the user; do not
raise the limits, because the headroom above the 2 GiB floor is ~0.5 GiB.

## Design / decisions

```mermaid
flowchart LR
    user["Person + MCP client<br/>(tailnet)"] -->|"1. sign in (PKCE)"| kc["Keycloak<br/>ai-identity"]
    user -->|"2. MCP call + JWT"| agw["agentgateway<br/>ai-mcp"]
    agw -->|"signing keys"| kc
    agw -->|"allowed calls only"| dns["dns-mcp server<br/>ai-mcp"]
    dns -->|"status, pause, resume"| blocky["Blocky API<br/>dns-adblock"]
    agw -->|"stdout, JSON"| logs["VictoriaLogs"]
```

- **agentgateway, not LiteLLM, for this path.** JWT/OIDC caller authentication
  is Enterprise in LiteLLM 1.115. agentgateway is Apache 2.0 and has
  `mcpAuthentication` (JWT) and `mcpAuthorization` (per-tool CEL rules, denied
  tools hidden from `tools/list`). Pinned to v1.8.1 by digest, standalone
  mode, read-only config from a ConfigMap, no admin UI exposed.
- **Two MCP routes side by side.** LiteLLM `/mcp/` keeps serving agents that
  hold virtual keys (machine identity). agentgateway serves people (OIDC
  identity). Neither calls the other. Dropped: chaining them, which would
  hide the person's identity behind a LiteLLM key.
- **Target service: Blocky.** Its API can pause blocking for a duration and
  re-enables itself. Dropped: Home Assistant (physical effects) and
  Kubernetes restarts (needs a ServiceAccount token with write access).
- **Tools and roles** (realm roles in the JWT, default-deny):

  | tool | effect | reader | operator |
  |------|--------|:---:|:---:|
  | `blocking_status` | read | yes | yes |
  | `check_domain` | read: is this domain blocked? | yes | yes |
  | `pause_blocking(minutes)` | write: pause ad lists, 1–15 min | no | yes |
  | `resume_blocking` | write: enable blocking now | no | yes |

- **What a pause can touch.** Only the `pro` and `supplemental` groups, fixed
  in the server and never taken from the caller. The `threats` list stays on.
  A pause affects every tailnet client, which is why it is capped at 15 min.
  Blocky restarts the timer on each call, so the server serializes writes and
  refuses a pause while one is active; otherwise repeated calls beat the cap.
  It never sends empty groups (disables everything) or a zero duration
  (disables indefinitely), and it does not retry.
- **Arguments are checked twice.** agentgateway 1.8.1 can read tool arguments
  in `mcpGuardrails` (not in `mcpAuthorization`), so the 1–15 limit is
  enforced there and again in the server. Both must reject null, booleans,
  strings, fractions, 0 and 16. `dns-mcp` logs one line per call it receives,
  so a test can prove that a refused call never reached it.
- **Rules use `allow`/`require`, never `deny`.** Upstream documents that a
  failing `deny` expression does not deny.
- **Keycloak:** pinned 26.8.x by digest, production mode (`start`), one realm
  `homelab` imported from git without users or secrets, one public client
  with PKCE, and a fixed audience mapper for the gateway (Keycloak's RFC 8707
  and client ID metadata document support is experimental, and the latter
  needs internet egress). Exact redirect URIs for Claude Code
  (`--client-id` + `--callback-port`) and MCP Inspector, with matching CORS
  origins on Keycloak and agentgateway, never `*`. Access tokens valid
  5 minutes, bounded sessions, no `offline_access`, brute-force protection
  on, password grant off. Tests use separate confidential clients, one of
  them without the audience mapper. Realm import only creates: later realm
  changes need `kcadm` or a database reset. Demo users are created by a script;
  passwords go to `~/.config/secure-ai-gateway/`, never to git or stdout.
- **Its own small Postgres**, not LiteLLM's, so an identity problem and a
  gateway problem stay separate. Neither database is in the nightly backup;
  recovery = re-import the realm and re-run the user script.
- **Namespaces:** `ai-identity` (Keycloak, Postgres) and `ai-mcp`
  (agentgateway, dns-mcp). Both default-deny, PSA `restricted`, no
  ServiceAccount token. The `ai-*` prefix brings them under the existing
  Kyverno policies, so `ai-03-allowed-registries` must learn the two new
  upstream images.
- **Exposure:** like the LiteLLM UI: a systemd port-forward on loopback plus
  `tailscale serve`, one HTTPS port each for Keycloak and agentgateway. The
  token issuer is the tailnet URL; agentgateway fetches the signing keys from
  the in-cluster Service (explicit `jwks.url`). A plain port-forward would
  also publish Keycloak's admin paths, so `tailscale serve` mounts only
  `/realms/homelab` and `/resources`, never `/`. agentgateway's own admin
  port is disabled or kept off the Service and network policy.
- **Audit log:** agentgateway access log as JSON on stdout. The cluster's log
  collector already ships every pod to VictoriaLogs (14 days). Fields: time,
  username, role, tool, validated arguments, decision, reason, added
  explicitly because the defaults lack them. Malformed arguments are logged as
  `redacted`: a caller can put a password in them. Never the token or headers.
- **Cross-repo change:** Blocky's NetworkPolicy in `homelab-apps` admits only
  Prometheus on port 4000, because that API has no authentication. It must
  also admit the `dns-mcp` pod, and nothing else. A NetworkPolicy opens the
  whole port, so the server is the only thing limiting which paths are used.
- **Secrets location:** `ai-secrets` applies every file in `secrets/sealed/`,
  including on clusters without `ai-identity`. The new ones live in
  `secrets/sealed-identity/`, synced only by the `ai-identity` Application.
- **Order:** `ai-identity` in sync wave 0, `ai-mcp` in wave 1. The homelab
  reads Kyverno policies from `main`, so T5 merges there first.
- **T1 comes first:** a throwaway proof in a scratch environment on the mini
  PC, with a stub MCP server and no access to Blocky. If it fails, the design
  changes before any chart exists. Creating it needs the user's approval of
  this spec. Its main risk is login discovery: agentgateway's Keycloak adapter
  fetches metadata from the public issuer, which default-deny blocks.

## Acceptance criteria

- AC1: IF a request reaches the MCP endpoint without a token, or with an
  expired token, a wrong issuer, a wrong audience or a bad signature, THEN THE
  SYSTEM SHALL answer 401 and `dns-mcp` SHALL log no call.
- AC2: WHEN a person signs in from a real MCP client (Claude Code or MCP
  Inspector) THE SYSTEM SHALL complete the browser login with PKCE and list
  tools, with no manually pasted token.
- AC3: WHEN a `reader` lists tools THE SYSTEM SHALL return only
  `blocking_status` and `check_domain`.
- AC4: IF a `reader` calls `pause_blocking` or `resume_blocking` directly THEN
  THE SYSTEM SHALL refuse, `dns-mcp` SHALL log no call, and Blocky's status
  SHALL be unchanged.
- AC5: WHEN an `operator` calls `pause_blocking(minutes=1)` THE SYSTEM SHALL
  pause only `pro` and `supplemental` (Blocky's reported disabled groups), and
  a known ad domain SHALL be blocked again within 90 s with no further call.
  IF a pause is already active THEN a second one SHALL be refused.
- AC6: IF `minutes` is missing, not an integer or outside 1–15 THEN THE SYSTEM
  SHALL refuse at the gateway, and the server SHALL refuse the same input when
  tested on its own.
- AC7: IF a signed-in person has neither role THEN THE SYSTEM SHALL list no
  tools and refuse every call.
- AC8: WHEN any tool call is allowed or refused THE SYSTEM SHALL write one log
  record with username, role, tool, validated arguments and decision,
  findable in VictoriaLogs, and no log SHALL contain a token or password. A
  401 is logged without identity fields.
- AC9: IF any pod other than agentgateway calls `dns-mcp`, or any pod other
  than `dns-mcp` and Prometheus calls Blocky's API, THEN THE SYSTEM SHALL drop
  the connection.
- AC10: IF Keycloak is down THEN THE SYSTEM SHALL never admit a request
  without a valid token, including when agentgateway starts while Keycloak is
  down; already issued tokens may work until they expire.
- AC11: WHILE the local model is loaded and both new namespaces are running
  THE SYSTEM SHALL keep more than 2 GiB available on the node.
- AC12: `make lint`, `make kyverno-test`, `make secrets-scan` and CI SHALL
  pass, and existing `make gateway-test` and `make verify-ai-netpol` with
  `PROFILE=cloud` SHALL show no new failures. The new network checks run only
  where namespace `ai-mcp` exists. CI includes `trivy config` and markdownlint.
- AC13: WHEN `make mcp-oidc-test` runs THE SYSTEM SHALL check AC1 and AC3–AC7
  end to end and print PASS/FAIL per case with no secrets, so the output can
  be published in the README.
- AC14: IF a tailnet client requests a Keycloak admin path THEN THE SYSTEM
  SHALL not serve it.

## Tasks

| id | task | covers | paths | verify | status |
|----|------|--------|-------|--------|--------|
| T1 | Proof before charts: Keycloak + agentgateway 1.8.1 with a stub MCP server. Confirm client login, role claim in CEL, hidden tools, argument limit, a log record for denied calls, memory use of each | AC1–AC3, AC6, AC8, AC11 | exchange dir only, nothing in the repo | written report with commands and output | verified |
| T2 | `dns-mcp` server: four tools, fixed groups, input checks, unit tests against a fake Blocky; image build in CI | AC4–AC6 | images/dns-mcp/**, .github/workflows/images.yml, .github/workflows/ci.yml, Makefile | `uv run pytest` | verified |
| T3 | Chart `ai-identity`: namespace, Keycloak, Postgres, realm import, network policies | AC2, AC10 | charts/ai-identity/** | `make lint` | verified |
| T4 | Chart `ai-mcp`: namespace, agentgateway with auth, role rules, argument limit and audit log, dns-mcp, network policies | AC1, AC3, AC4, AC6–AC9 | charts/ai-mcp/** | `make lint` | verified |
| T5 | Kyverno: allow the two upstream images, with good and bad fixtures | AC12 | policies/kyverno/** | `make kyverno-test` | verified |
| T6 | Secrets and users: sealed database and admin credentials, demo-user script | AC2, AC8 | scripts/seal-secrets.sh, scripts/mcp-users.sh, secrets/sealed-identity/**, Makefile | `make secrets-scan` | verified |
| T7 | Homelab wiring (`homelab` branch): two ArgoCD Applications, two port-forward units | AC2, AC14 | gitops-homelab-cloud/**, scripts/*.service, scripts/lint.sh | `make lint` | verified |
| T8 | `homelab-apps`: admit `dns-mcp` to Blocky port 4000 (separate PR) | AC9 | homelab-apps: charts/blocky/** | `make lint` there | verified |
| T9 | End-to-end test script and new network paths | AC1, AC3–AC7, AC9, AC13 | scripts/mcp-oidc-test.sh, scripts/verify-ai-netpol.sh, Makefile | `bash -n`, then live in T11 | verified |
| T10 | Docs: README section with diagram, role table and test output; rollback steps | AC13 | README.md, CLAUDE.md, docs/architecture.md | markdownlint | verified |
| T11 | Live rollout (claude): merge, sync, `tailscale serve`, run every AC, measure memory with the model loaded | all | cluster, mini PC | AC commands | verified |

Live results (2026-12-27): `LIVE_PAUSE=1 make mcp-oidc-test`,
`PROFILE=cloud make verify-ai-netpol` and `PROFILE=cloud make gateway-test` all
pass. Claude Code signed in with PKCE as the demo reader and saw only the two
read tools; a script submitted the browser form. With the local model loaded
the node kept 4.8 GiB available (AC11). AC10 was tested in T1 with the same
images in a throwaway namespace, not repeated on the final deployment. MCP
Inspector was not tested.

Rollback: remove the two Application files from git (ArgoCD prunes both namespaces), turn
off the two `tailscale serve` ports, revert the Blocky policy PR. Nothing
existing depends on the new parts.

## Open questions

None. Resolved on 2026-12-27:

- Q0 (user): LiteLLM guardrails and request visibility came first; done.
- Q1: no separate approval step for writes. The `operator` role, the 15-minute
  cap and the automatic undo are the control. A real approval needs a second
  channel and would be its own spec.
- Q2: a demo pause may turn off ad blocking for every tailnet device. Live
  tests use one minute only, and the `threats` list stays on.
- The user asked for autonomous work without answering Q1 and Q2 one by one;
  both use the default this spec had proposed.
- Who writes code (user): codex and gemini work in parallel on separate tasks
  and worktrees. Each reviews what the other wrote.
