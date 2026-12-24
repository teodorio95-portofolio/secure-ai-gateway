# Homelab agent notes

## LiteLLM upgrade gotchas

- LiteLLM 1.115 uses the [vendored chart](charts/vendor/litellm/VENDORED.md) from `BerriAI/litellm` at `ef506e3adba5ac880e315514593d6fa479cfe146`. `scripts/lint.sh` renders the local chart with the Application's profile values.
- Sync `secure-ai-gateway` first. If `litellm` auto-synced the old chart with new values, run `argocd app terminate-op litellm`, wait for termination, then sync `litellm` against the updated source.
- The unified LiteLLM image runs as UID/GID `65532`. Keep `masterKey.secretKey: masterkey` for the existing SealedSecret.
- Upgrading from 1.106 adds `app.kubernetes.io/component=proxy` to the immutable Deployment selector. Recreate only `Deployment/litellm` once during upgrade and again during rollback. Follow the [backup and rollback runbook](README.md#upgrading-litellm-1106---1115-and-rollback).
