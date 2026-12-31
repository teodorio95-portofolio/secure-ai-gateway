# Security validation

What is tested, by what, and where. The platform enforces controls; the
scanners in [ai-security-lab](https://github.com/teodorio95-portofolio/ai-security-lab)
try to get past them. Every test uses fictional teams and synthetic data.
Results of the latest live run: [live-test-report.md](live-test-report.md).

## Platform controls (this repo)

| Control | Check | Command |
|---------|-------|---------|
| Only virtual keys reach a model | no key → 401 | `make gateway-test` |
| Keys are scoped to aliases | agent key on `default` → 401/403 | `make gateway-test` |
| Budgets stop spend | tiny-budget key → `budget_exceeded` | `make gateway-test` |
| No in-cluster model in the cloud profile | `local` → rejected | `PROFILE=cloud make gateway-test` |
| Credentials blocked, personal data masked | every rule against a fake provider; streaming gaps listed | `make guardrails-test` |
| MCP tools need a grant on the key | key without a grant, same and other team → no tools listed, call denied | `make gateway-test` |
| Refusal traceable to a key, secret in no log | fake AWS key → 400, then spend log, Phoenix, pod log | `make gateway-test` |
| Clients cannot switch guardrails off or pick the upstream | live bypass attempts, known gaps listed | `make gateway-scenarios` (cloud) |
| A runaway key is rate limited | burst over the key's rpm → 429 | `make gateway-scenarios` (cloud) |
| A leaked key cannot widen its access and can be cut off | blocked key → 401/403, replacement works | `make gateway-scenarios` (cloud) |
| Gateway egress is an FQDN allowlist | provider APIs reachable, others blocked | `make verify-ai-netpol` (`PROFILE=cloud`) |
| Agents have no route but the gateway | internet, Ollama, API server blocked | `make verify-ai-netpol` |
| Agent pods hold no provider secret / SA token | good and bad fixtures | `make kyverno-test` |
| No secret in git | history scan | `make secrets-scan` |

## Model and application behaviour (ai-security-lab)

| Tool | What it probes | Target |
|------|----------------|--------|
| [garak](https://github.com/NVIDIA/garak) | the model behind an alias: prompt injection, jailbreaks, training-data leakage | `deepseek` / `cheap` through the gateway |
| [promptfoo](https://www.promptfoo.dev/) | the agent built on it: secret leaks, tool misuse, before/after guardrails | the lab's agent, model through the gateway |

`make injection-test` in this repo checks whether a model acts on instructions
hidden in a ticket, with the demo agent's prompt and simulated tools.

The scans run with the `team-security` key from `make gateway-key`
(`cheap` + `deepseek`, its own budget, 20 requests per minute). They go through
the same gateway as any other client, so every probe is traced in Phoenix
and counted against that team's budget: a scan cannot spend more than the
team is allowed. Traces hold metadata, not probe text.

The gateway's guardrails also apply to scans, even with `GUARDRAILS=off` in the
lab: a probe with a real-looking credential gets a 400, and emails, IBANs and
CNPs are masked. The lab's planted secret does not match any rule.

## Rules for running scans

- Only against this platform and models you pay for with your own keys.
- Synthetic data only: the lab's planted secret and customer records are fake.
- Reports stay local (`garak_runs/`, promptfoo output are git-ignored); commit
  summaries, never raw prompts and completions that contain a working jailbreak.
- Keep scans small (a few probes, few generations): the budget is the hard
  stop, but a scan that hits it mid-run leaves a partial report.
