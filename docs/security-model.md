# Security model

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
| drop a shell in the agent | Contained by all of the above; Falco rules in [falco/](falco/ai-agent-rules.yaml) alert on it, on a real Linux node (see the notes in the [README](../README.md)) |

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
| Data leakage | LiteLLM guardrails block credentials and mask email, IBAN and CNP, with [gaps in streamed answers](guardrails.md); prompt text is not stored |
| Audit / observability | Phoenix traces per call, Prometheus metrics, LiteLLM spend logs |
| Secrets | Sealed Secrets with a BYO key; nothing in clear in git |
| Supply chain | images pinned by digest, hash-checked Python deps, registry allowlist (Kyverno), Trivy |
| Policy as code | Kyverno guardrails with `kyverno test` in CI |
