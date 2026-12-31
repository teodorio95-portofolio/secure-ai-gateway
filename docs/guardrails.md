# Guardrails and what admins can see

LiteLLM checks the content of every request against rules in
[values/litellm.yaml](../values/litellm.yaml). They run inside the proxy, apply to
every team and key, and a caller cannot switch them off.

| Action | What | Where |
|--------|------|-------|
| **Block** (400; an error event if the stream already started) | AWS access key IDs, temporary ones included; GitHub, GitLab, Slack, OpenAI, Anthropic and Gemini tokens; private key headers | requests, responses, MCP arguments and results |
| **Mask** | email addresses; IBANs without spaces, for Romania and the European countries listed in the values file | same |
| **Mask** | Romanian CNP, with date and check digit validated | requests and MCP arguments |

**Known gap: streamed answers are only partly checked.** With `"stream": true`,
LiteLLM 1.115.0 returns these values unchanged:

| Streamed answer | Credentials | Email, IBAN |
|-----------------|:---:|:---:|
| `/v1/chat/completions`, text | blocked | masked |
| `/v1/chat/completions`, tool-call arguments | **not caught** | **not caught** |
| `/v1/messages`, text | blocked | **not caught** |
| `/v1/responses`, text | **not caught** | **not caught** |

Without streaming, all four are filtered. Requests are filtered before the
provider is called; with streaming on, that is tested on `/v1/chat/completions`.
Tool-call arguments on `/v1/messages` and `/v1/responses` are not tested.

`make guardrails-test` starts the pinned LiteLLM version with this config and
fake providers and proves that every rule fires. It prints the known gaps as
`GAP` and fails when one of them opens or closes. It needs no cluster and no
keys, and CI runs it too. This matters because LiteLLM starts without a guardrail whose
pattern name has a typo, and still lists it as present.

## Demo: a refused secret and who sent it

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

## What a gateway admin sees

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

## What still belongs on the laptop

| Rule | Gateway | Local tooling |
|------|:---:|:---:|
| Secrets and personal data sent to a model | yes | optional first check |
| Budgets, models, MCP servers a team may use | yes | no |
| Dangerous commands, file access | no | yes |
| Local MCP servers and skills | no | yes |

Not caught: the streamed answers listed above, encoded or split secrets, passwords without a known shape, personal
data in free text, and prompt injection. A secret refused here has already
left the laptop and reached the gateway, so rotate it. Rules per team or per key need
LiteLLM Enterprise.

Rollback: revert the change in `values/litellm.yaml` and
`values/litellm-bootstrap.yaml`; ArgoCD restarts LiteLLM with the previous
config. No data or schema changes.
