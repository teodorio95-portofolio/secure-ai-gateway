# MCP gateway

The demo agent uses its `demo-agent` virtual key for chat and tools. Cilium
allows the agent to reach LiteLLM and DNS. Only the LiteLLM proxy can reach
`mcp-server:8000`. The agent sends `x-litellm-api-key: Bearer <key>` to
`http://litellm.ai-gateway.svc.cluster.local:4000/mcp/`. LiteLLM forwards
Streamable HTTP requests to `http://mcp-server.ai-agents.svc.cluster.local:8000/mcp`.

Run `make gateway-ui` and open **MCP Servers** in the admin UI. Select
`support-mcp` to inspect `lookup_ticket` and `get_runbook`. On the aggregate
endpoint, LiteLLM prefixes tool names, for example `support-mcp_lookup_ticket`.
The agent discovers the names before calling the tools.

```bash
make agent-ask Q="Which runbook applies to TCK-1003?"
PROFILE=cloud make verify-ai-netpol
```

Expect a ticket lookup and the `refunds-pending` runbook. The network test
must block the agent's direct MCP connection and allow the proxy's.

## Grant tool access

Only `team-support` and its `demo-agent` key have a grant. To grant another
team access, add the following field to its entry in `charts/ai-gateway/values.yaml`
and in the cloud overlay `values-cloud.yaml`. Grant the same field to each
authorized key through `/key/update` or `/key/generate`. The cloud overlay
replaces the full team list. Keys require an explicit grant even within
an authorized team.

```yaml
object_permission:
  mcp_servers: [support-mcp]
```

After the `ai-gateway` ConfigMap syncs, run `make gateway-bootstrap` and
check the `litellm-bootstrap` PostSync Job. It sends team and agent key
permissions on creation and update. Publish `demo-agent:0.2.0` to GHCR
before syncing the cloud agent.

## Check MCP access with curl

Keep `make gateway-ui` running in another terminal. These requests use the
stateless MCP endpoint. An anonymous request and an invalid key must each
return HTTP 401 or 403.

```bash
mcp_url=http://127.0.0.1:4000/mcp/
list='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
mcp_post() {
  local body=$1
  shift
  curl -sS --max-time 30 "$mcp_url" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -H 'MCP-Protocol-Version: 2025-11-25' \
    -d "$body" -w '\nHTTP %{http_code}\n' "$@"
}
mcp_post "$list"
mcp_post "$list" -H 'x-litellm-api-key: Bearer sk-invalid'
```

Use an existing virtual key without MCP permission, such as `teodor-test`.
The key is read from the local env file and passed to curl on stdin.

```bash
(
  set +x
  . "$HOME/.config/secure-ai-gateway/teodor-test.env" || exit 1
  restricted_post() {
    printf 'header = "x-litellm-api-key: Bearer %s"\n' "$OPENAI_API_KEY" |
      mcp_post "$1" --config -
  }
  restricted_post "$list"
  params='{"name":"support-mcp_lookup_ticket","arguments":{"ticket_id":"TCK-1003"}}'
  restricted_post "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":$params}"
)
```

Inspect the JSON or SSE `data:` payload even on HTTP 200. The list must
contain no `support-mcp` tools. The call must return an access error or
an MCP error result and never return the ticket.

Every call is traced to **Arize Phoenix** (team, key alias, model, tokens, cost,
latency, never the text) and counted on LiteLLM's Prometheus `/metrics`.
