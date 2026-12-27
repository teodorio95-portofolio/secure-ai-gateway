# Homelab agent notes

## LiteLLM upgrade gotchas

- LiteLLM 1.115 uses the [vendored chart](charts/vendor/litellm/VENDORED.md) from `BerriAI/litellm` at `ef506e3adba5ac880e315514593d6fa479cfe146`. `scripts/lint.sh` renders the local chart with the Application's profile values.
- Sync `secure-ai-gateway` first. If `litellm` auto-synced the old chart with new values, run `argocd app terminate-op litellm`, wait for termination, then sync `litellm` against the updated source.
- The unified LiteLLM image runs as UID/GID `65532`. Keep `masterKey.secretKey: masterkey` for the existing SealedSecret.
- Upgrading from 1.106 adds `app.kubernetes.io/component=proxy` to the immutable Deployment selector. Recreate only `Deployment/litellm` once during upgrade and again during rollback. Follow the [backup and rollback runbook](README.md#upgrading-litellm-1106---1115-and-rollback).
- LiteLLM skips a guardrail with an invalid pattern name, starts anyway and still lists it in `/guardrails/list`; run `make guardrails-test` after any change to `guardrails` in `values/litellm.yaml`.
- Keep `turn_off_message_logging: true`: without it Phoenix stores the original text of requests a guardrail blocked.
- The MCP redaction hook (`mcp_redaction.py` in `values/litellm-bootstrap.yaml`) patches an internal function and refuses to start on any LiteLLM version but the pinned one. On an upgrade, review it, update its version check and rename its ConfigMap to the new content hash.

## MCP OIDC gotchas

- `agentgateway` exits at startup if Keycloak JWKS cannot be fetched (fail-closed by design). Its `${PUBLIC_HOST}` placeholders are expanded at runtime from Secret `public-endpoint`; never commit a real tailnet hostname.
- Keycloak imports the realm only when the `homelab` realm does not exist; later realm changes need `kcadm.sh` or a database reset. Seal identity secrets opt-in with `WITH_IDENTITY=1 PUBLIC_HOST=<host> make seal-secrets`.
