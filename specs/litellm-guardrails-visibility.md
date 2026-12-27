# LiteLLM guardrails and request visibility

Status: done (2026-12-27; approved by the user the same day)
Branch: feat/litellm-guardrails   Base: main (then cherry-pick to `homelab`)

## Goal

The gateway controls who may call which model and how much they spend, but it
does not look at what is sent. Add guardrails that refuse credentials and mask
personal data before a request leaves for a provider, and make each decision
traceable to the virtual key that caused it, without storing the prompt or the
secret itself. The demo: send a fake AWS key, see it refused, then find in the
log which key sent it, while no log contains the key.

## Non-goals

- No Presidio or other ML detector (extra pods, ~2-4 GiB estimated).
- No claim to stop prompt injection, encoded or split secrets, or anything a
  client does without going through LiteLLM (local MCP servers, local files).
- No per-team or per-key guardrails (Enterprise in LiteLLM).
- No Prometheus scraping, dashboard or alert: nothing scrapes LiteLLM today.
- No OIDC (parked in `mcp-oidc-gateway.md`), no new models, teams or budgets.
- No deletion of traces already stored in Phoenix.

## Measured before this draft (2026-12-27)

LiteLLM 1.115.0 from PyPI, run locally with a stub provider and a stub trace
collector; not the container image, no database, no cluster.

| check | result |
|-------|--------|
| Fake AWS key in chat (user or system), `/v1/messages`, `/v1/responses`, `/v1/embeddings` | 400, provider received nothing |
| Email, IBAN, valid CNP in a prompt | masked in what the provider received |
| Key or email in a response, plain and streamed | blocked / masked |
| Caller sends `guardrails: []` and `disable_global_guardrails` | still blocked |
| Blocked key in the trace export, current settings | **exported in clear text** |
| Same with `turn_off_message_logging: true` | absent; `user.id`, guardrail name and status still there |
| One unknown pattern name in the config | **proxy starts without that guardrail, yet `/guardrails/list` still shows it** |
| Fake key in base64 | passes (documented limit) |

Live homelab, read-only: 89 spend-log rows, none with prompt text stored.
Not checked: what a guardrail refusal writes to the spend log. From source it
is a failure row with key alias, team and guardrail name; T5 proves it live. If
it does not hold, the rollout is reverted and the spec returns to the user.

## Design / decisions

- **Built-in filter plus one small custom rule**, both in-process, in
  `values/litellm.yaml`, so the local and cloud profiles both get them.
- **Block credentials, mask personal data:**

  | action | what |
  |--------|------|
  | block | AWS access key ID, GitHub, GitLab, Slack, OpenAI, Anthropic and Gemini tokens, private key header |
  | mask | email, IBAN, Romanian CNP (date and check digit validated) |

  Left out because they match ordinary numbers or text: AWS secret key (any 40
  characters), generic API key, credit card (no Luhn check), phone, IP address.
- **Applied at four points:** request, response (including streams), MCP tool
  arguments and MCP tool results.
- **CNP is masked in requests and MCP tool arguments only.** LiteLLM's inline
  custom rule does not support MCP results and cannot guarantee masking in a
  stream (both peers, from source). What goes to a provider is still covered:
  an MCP result is sent to the model inside the next request. Dropped: a
  mounted Python hook, one more file and mount to maintain on each upgrade.
- **Prompt text is not kept anywhere.** `turn_off_message_logging: true`;
  `store_prompts_in_spend_logs` stays off, set explicitly, and tracebacks are
  kept out of the spend log (`LITELLM_SUPPRESS_SPEND_LOG_TRACEBACKS`). LiteLLM
  strips a caller's attempt to undo this unless the key or team has
  `allow_client_message_redaction_opt_out`; we never set it. Cost: Phoenix shows
  model, tokens, latency, identity and guardrail result, no longer the
  conversation. Dropped: keeping text in Phoenix, because it also keeps every
  blocked secret.
- **MCP arguments need a small hook (found in T2).** LiteLLM's redaction skips
  `mcp_tool_call_metadata.arguments`, so even a refused MCP secret reached the
  trace export, and from source the spend log too. No setting covers it. A
  mounted Python callback removes arguments and results from that field before
  any log is written; tool and server names stay. Dropped: turning off traces
  for MCP, which would also lose who called which tool.
- **Identity = virtual key alias and team.** The `user` field in a request is
  chosen by the caller and proves nothing.
- **A guardrail counts as active only if a test saw it refuse something.** A
  typo disables it silently, so a test starts LiteLLM with the config rendered
  from our values, against a stub provider, and exercises every rule. It runs
  in CI and needs no cluster, provider key or cost. It pins the same LiteLLM
  version as the image and fails if the two differ.
- **Test secrets are built at run time**, so gitleaks needs no exception.

## Acceptance criteria

- AC1: WHEN a request to chat, messages, responses or embeddings contains a
  credential from the block list THE SYSTEM SHALL answer 400 naming the
  pattern, and the provider SHALL receive nothing.
- AC2: WHEN a request contains an email, IBAN or valid CNP THE SYSTEM SHALL
  send the provider the masked text and complete the request.
- AC3: WHEN a response contains a listed credential, email or IBAN, streamed or
  not, THE SYSTEM SHALL block or mask it before the client receives it.
- AC4: WHEN an MCP tool call through the gateway has a listed value in its
  arguments, or a credential, email or IBAN in its result, THE SYSTEM SHALL
  block or mask it. A blocked result does not undo the tool's effect.
- AC5: IF a caller tries to switch guardrails or log redaction off, in the
  body, metadata or headers, THEN THE SYSTEM SHALL still apply both.
- AC6: WHEN a request is refused THE SYSTEM SHALL leave a spend-log record
  with key alias, team, time and guardrail name.
- AC7: WHEN any request is refused or masked THE SYSTEM SHALL keep the original
  value out of the spend log, Phoenix traces and pod logs.
- AC8: IF a guardrail is missing or misconfigured THEN `make guardrails-test`
  and CI SHALL fail.
- AC9: WHEN ordinary text has a 13-digit timestamp, a number with a wrong CNP
  check digit or impossible date, an IP address, a ticket ID or the planted
  test string of `ai-security-lab` THE SYSTEM SHALL leave it unchanged.
- AC10: `make lint`, `make secrets-scan` and CI SHALL pass, and live
  `PROFILE=cloud make gateway-test` SHALL pass with the new guardrail checks.

## Tasks

| id | task | covers | paths | verify | status |
|----|------|--------|-------|--------|--------|
| T1 | Guardrail and logging config | AC1-AC5, AC7, AC9 | values/litellm.yaml | `make lint` | verified |
| T2 | Offline test: rendered config, stub provider, trace collector and MCP server; `make guardrails-test`; CI job | AC1-AC5, AC7-AC9 | tests/guardrails/**, Makefile, .github/workflows/ci.yml | `make guardrails-test` | verified |
| T3 | Live checks: refusal, mask, spend-log identity, no secret in any log | AC1, AC2, AC6, AC7, AC10 | scripts/gateway-test.sh, Makefile | `bash -n`, live in T5 | verified |
| T4 | Docs: what is blocked, what admins see, limits, demo, rollback | - | README.md, CLAUDE.md, docs/architecture.md, docs/security-validation.md | markdownlint | verified |
| T6 | Hook that removes MCP arguments and results from logged metadata | AC7 | values/litellm.yaml, values/litellm-bootstrap.yaml, tests/guardrails/** | `make guardrails-test`, `make lint` | verified |
| T7 | Review fixes: CNP county, sequence and digit boundaries; per-country IBAN regex; missed credential variants | AC1-AC3, AC9 | values/litellm.yaml, tests/guardrails/** | `make guardrails-test`, `make lint` | verified |
| T5 | Rollout (claude): PR to `main`, cherry-pick PR to `homelab` (conflicts expected in CLAUDE.md, Makefile, ci.yml: the branches differ there), sync, live checks | AC6, AC7, AC10 | cluster | `PROFILE=cloud make gateway-test` | verified |

Rollback: revert the `homelab` PR; ArgoCD restarts LiteLLM with the old config.
No data or schema changes.

## Reviews

Codex (feasibility) and gemini (gaps), 2026-12-27; findings folded in above.

## Result

Live on the homelab since 2026-12-27 (PRs #28 and #29). `PROFILE=cloud make
gateway-test`: 18 of 18 pass. The seven guardrail checks all failed before the
rollout. A refusal leaves a spend-log row with key alias, team and guardrail
name, and no original value was found in the spend log, Phoenix or the pod log.

## Open questions

- Q1 resolved 2026-12-27 (user): Phoenix no longer shows the text of prompts and
  answers.
