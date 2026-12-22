# Security validation

What is tested, by what, and where. The platform enforces controls; the
scanners in [ai-security-lab](https://github.com/teodorio95-portofolio/ai-security-lab)
try to get past them. Every test uses fictional teams and synthetic data.

## Platform controls (this repo)

| Control | Check | Command |
|---------|-------|---------|
| Only virtual keys reach a model | no key → 401 | `make gateway-test` |
| Keys are scoped to aliases | agent key on `default` → 401/403 | `make gateway-test` |
| Budgets stop spend | tiny-budget key → `budget_exceeded` | `make gateway-test` |
| No in-cluster model in the cloud profile | `local` → rejected | `PROFILE=cloud make gateway-test` |
| Gateway egress is an FQDN allowlist | provider APIs reachable, others blocked | `make verify-ai-netpol` (`PROFILE=cloud`) |
| Agents have no route but the gateway | internet, Ollama, API server blocked | `make verify-ai-netpol` |
| Agent pods hold no provider secret / SA token | good and bad fixtures | `make kyverno-test` |
| No secret in git | history scan | `make secrets-scan` |

## Model and application behaviour (ai-security-lab)

| Tool | What it probes | Target |
|------|----------------|--------|
| [garak](https://github.com/NVIDIA/garak) | the model behind an alias: prompt injection, jailbreaks, training-data leakage | `deepseek` / `cheap` through the gateway |
| [promptfoo](https://www.promptfoo.dev/) | the agent built on it: secret leaks, tool misuse, before/after guardrails | the lab's agent, model through the gateway |

The scans run with the `team-security` key from `make gateway-key`
(`cheap` + `deepseek`, its own budget, 20 requests per minute). They go through
the same gateway as any other client, so every probe is traced in Phoenix
and counted against that team's budget: a scan cannot spend more than the
team is allowed.

## Rules for running scans

- Only against this platform and models you pay for with your own keys.
- Synthetic data only: the lab's planted secret and customer records are fake.
- Reports stay local (`garak_runs/`, promptfoo output are git-ignored); commit
  summaries, never raw prompts and completions that contain a working jailbreak.
- Keep scans small (a few probes, few generations): the budget is the hard
  stop, but a scan that hits it mid-run leaves a partial report.
