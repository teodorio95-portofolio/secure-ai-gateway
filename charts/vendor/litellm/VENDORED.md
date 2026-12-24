# Vendored LiteLLM chart

The 78 upstream files come from [BerriAI/litellm](https://github.com/BerriAI/litellm/tree/ef506e3adba5ac880e315514593d6fa479cfe146/litellm/deploy/helm/litellm)
at commit `ef506e3adba5ac880e315514593d6fa479cfe146` (tag `v1.115.0`).
This provenance note is the only local addition.

Refresh from the repository root. The command checks the tag against the
pin before replacing the chart and preserves this note. Update the tag and
SHA together for a new release, then review the diff and run `make lint`.

```bash
tmp=$(mktemp -d) && git clone --depth 1 --filter=blob:none --sparse --branch v1.115.0 https://github.com/BerriAI/litellm.git "$tmp" && test "$(git -C "$tmp" rev-parse HEAD)" = ef506e3adba5ac880e315514593d6fa479cfe146 && git -C "$tmp" sparse-checkout set litellm/deploy/helm/litellm && rsync -a --delete --exclude=/VENDORED.md "$tmp/litellm/deploy/helm/litellm/" charts/vendor/litellm/
```
