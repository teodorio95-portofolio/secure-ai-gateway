# Homelab agent notes

## LiteLLM upgrade gotchas

- LiteLLM 1.115 uses the Git chart at `litellm/deploy/helm/litellm` in `BerriAI/litellm`, pinned to `ef506e3adba5ac880e315514593d6fa479cfe146`. `scripts/lint.sh` renders the pinned Git chart with the Application's profile values.
- The unified LiteLLM image runs as UID/GID `65532`. Keep `masterKey.secretKey: masterkey` for the existing SealedSecret.
- Upgrading from 1.106 adds `app.kubernetes.io/component=proxy` to the immutable Deployment selector. Recreate only `Deployment/litellm` once during upgrade and again during rollback. Follow the [backup and rollback runbook](README.md#upgrading-litellm-1106---1115-and-rollback).
