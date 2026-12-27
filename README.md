# secure-ai-gateway

> A **governed, observable and isolated LLM platform** on top of the
> [secure-k8s-lab](https://github.com/teodorio95-portofolio/secure-k8s-lab)
> cluster: every model call goes through one gateway that knows who is calling,
> what it costs and where it is allowed to go.

## The story this repo tells

> "Agents in this cluster can't reach the internet. Every LLM call goes through a
> gateway that enforces per-team keys, budgets and rate limits, is traced end to
> end, and a prompt-injected agent can't pivot anywhere."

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

Clients call model aliases with a virtual key that belongs to a team with a
budget and rate limits. Paid aliases fall back to the next provider and finally
to the in-cluster model, so the lab needs **no paid API key**. The
[cloud profile](docs/cloud-profile.md) uses provider APIs only.

## Quick start

Prerequisites: the tooling of secure-k8s-lab (Colima/Docker, k3d, kubectl, helm),
`kubeseal` 0.40, `openssl`, and **6 CPU / 10 GiB** for Colima.

```bash
# once: wire this repo into secure-k8s-lab, then commit + push there
make wire-lab

# in secure-k8s-lab
make up

# here
make build-images          # Ollama+model, MCP server, agent → k3d (≈3 GB, once)
make sealing-key-install   # your sealing key → the SealedSecrets in git decrypt
make apps-status           # wait for Synced/Healthy (~5 min the first time)

make gateway-test          # auth, team scope, provider fallback, budget
make verify-ai-netpol      # each network path BLOCKED or REACHABLE as designed
make agent-ask Q="What is the status of ticket TCK-1003?"
```

UIs: `make gateway-ui` (LiteLLM, port 4000) and `make traces-ui` (Phoenix, port
6006). `make help` lists every target.

The SealedSecrets open only with the author's key. A fork first runs
`make sealing-key && make seal-secrets` and commits the result; see
[secrets/README.md](secrets/README.md).

## What a compromised agent can do

| It tries to… | Result |
|--------------|--------|
| reach the internet, the Kubernetes API or a model directly | Blocked by network policy |
| steal a provider API key | Only the gateway holds them |
| use a model or tool its team does not have | Refused by the gateway |
| run up costs | Capped by the key's and the team's budget and rate limits |
| send a credential in a known format | Refused; encoded or split secrets are **not** caught |

It can still spend its own key's remaining budget and read what its tools return.
Prompt injection is **not** filtered. The full table is in the
[security model](docs/security-model.md).

## Documentation

| Topic | Where |
|-------|-------|
| Design decisions and trade-offs | [architecture.md](docs/architecture.md) |
| Cloud profile: aliases, provider keys, teams | [cloud-profile.md](docs/cloud-profile.md) |
| Secrets, inventory and rotation | [secrets/README.md](secrets/README.md) |
| Guardrails and what a gateway admin sees | [guardrails.md](docs/guardrails.md) |
| MCP tools through LiteLLM | [mcp-gateway.md](docs/mcp-gateway.md) |
| MCP with a person's identity (Keycloak, agentgateway) | [mcp-oidc.md](docs/mcp-oidc.md) |
| Threats and the controls against them | [security-model.md](docs/security-model.md) |
| What is tested and with which command | [security-validation.md](docs/security-validation.md) |
| Results of the latest live tests | [live-test-report.md](docs/live-test-report.md) |
| LiteLLM upgrade, backup and rollback | [litellm-upgrade.md](docs/litellm-upgrade.md) |

## Repository layout

```text
charts/         our charts, one per zone, each with its own network policies
gitops/         ArgoCD Applications; gitops-cloud/ overrides them for the cloud profile
values/         values for upstream charts (LiteLLM, Phoenix, Sealed Secrets)
images/         Dockerfiles: Ollama + model, demo agent, MCP servers
policies/       Kyverno policies and their tests
secrets/        public sealing certificate and SealedSecrets (ciphertext only)
scripts/        lint, sealing and live checks
tests/          offline guardrail and MCP tests
specs/          specs of the larger changes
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
