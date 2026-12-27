# Cloud profile (provider APIs only)

The [default profile](../README.md#quick-start) is keyless by design. The **cloud profile** runs the
same platform with pay-per-use provider APIs only: no in-cluster model, no
fallback to one, no Ollama route in the gateway's cage.

| Alias | Provider | Falls back to |
|-------|----------|---------------|
| `default` | Anthropic API (Sonnet) | `deepseek`, then `cheap` |
| `opus` | Anthropic API (Opus) | none: picked on purpose |
| `haiku` | Anthropic API (Haiku) | none |
| `fable` | Anthropic API (`claude-fable-5-2`) | none |
| `cheap` | OpenAI API | `deepseek` |
| `deepseek` | DeepSeek API (`deepseek-flash`) | `cheap` |

DeepSeek is hosted in China and may use API data under its own terms.
Use synthetic lab data only.

Four fictional teams (`payments`, `engineering`, `support`, `security`) share a
$10 monthly ceiling, declared in
[charts/ai-gateway/values-cloud.yaml](../charts/ai-gateway/values-cloud.yaml).

```bash
# provider keys from each console, with billing on; never committed in clear
WITH_PROVIDERS=1 ANTHROPIC_API_KEY=… OPENAI_API_KEY=… DEEPSEEK_API_KEY=… make seal-secrets
make wire-lab-cloud              # instead of wire-lab; commit + push in secure-k8s-lab
PROFILE=cloud make gateway-test  # a few 16-token calls, a fraction of a cent
PROFILE=cloud make verify-ai-netpol
make gateway-key                 # team-security key for ai-security-lab → ~/.config/…
```

Commit and push `secrets/sealed/ai-gateway-llm-provider-keys.yaml` on the
branch the cluster reads (`main` for `gitops-cloud/`, `homelab` for
`gitops-homelab-cloud/`) before testing. Provider key environment variables
are read at pod startup. After the SealedSecret syncs, run
`make gateway-restart` (or `kubectl -n ai-gateway rollout restart deploy/litellm`)
and wait for the proxy to become ready. Repeat after rotating provider keys.

The cloud profile needs no `make build-images`: the MCP server and demo agent
are pulled from GHCR (`ghcr.io/teodorio95-portofolio/secure-ai-gateway/*`,
linux/amd64), published by `.github/workflows/images.yml` on every push that
touches `images/mcp-server` or `images/demo-agent`. Bump the tag in the
workflow matrix and in `charts/ai-agents/values-cloud.yaml` together.

After changing `teams` or `agentKey` in the gateway chart values, let the
`ai-gateway` Application sync its ConfigMap, then run `make gateway-bootstrap`.
A ConfigMap-only change does not trigger the LiteLLM PostSync Job.

When migrating an existing cloud profile to DeepSeek, reseal all three provider
keys as shown above and apply the updated team and agent configuration. Revoke
and recreate any scanner virtual keys scoped to the former provider alias.
`make gateway-key` keeps existing local env files, so remove the revoked
key’s env file before issuing a replacement.

Set a monthly budget alert in every provider console as well: the gateway caps
what goes through it, the provider caps the key itself. Security testing of the
platform: [docs/security-validation.md](security-validation.md); latest live
results: [docs/live-test-report.md](live-test-report.md).
