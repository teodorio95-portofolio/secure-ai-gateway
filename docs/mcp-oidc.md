# MCP access with a person's identity

LiteLLM's `/mcp/` endpoint identifies an agent by virtual key (machine identity).
A second, separate MCP path identifies a **person** through Keycloak (OIDC with
PKCE), authorizes each tool from the person's realm role in agentgateway, and
logs every allowed and refused call with the caller's username and role. The
tools act on Blocky (the homelab DNS ad blocker), with one bounded, self-undoing
write (`pause_blocking`). Neither path calls the other.

```mermaid
flowchart LR
    user["Person + MCP client<br/>(tailnet)"] -->|"1. sign in (PKCE)"| kc["Keycloak<br/>ai-identity"]
    user -->|"2. MCP call + JWT"| agw["agentgateway<br/>ai-mcp"]
    agw -->|"JWKS (in-cluster)"| kc
    agw -->|"allowed calls only"| dns["dns-mcp<br/>ai-mcp"]
    dns -->|"status, query, pause, resume"| blocky["Blocky API<br/>dns-adblock"]
    agw -->|"stdout JSON"| logs["VictoriaLogs"]
```

## Tools and roles

Realm roles in the JWT control tool visibility and execution (default-deny). A
signed-in user with neither role sees no tools and every call is refused.

| Tool | Effect | `reader` | `operator` |
|------|--------|:--------:|:----------:|
| `blocking_status` | read Blocky blocking status | yes | yes |
| `check_domain` | read: query whether an ASCII domain is blocked | yes | yes |
| `pause_blocking(minutes)` | write: pause `pro` and `supplemental` lists for 1–15 min (`threats` stays on) | no | yes |
| `resume_blocking` | write: re-enable blocking immediately | no | yes |

`minutes` is checked twice: in agentgateway's `mcpGuardrails` CEL rule and again
in `dns-mcp`. Both reject missing values, booleans, strings, fractions, 0 and
values above 15. `dns-mcp` serializes writes and refuses a second pause while
one is already active.

## Connect Claude Code

Replace `homelab.example.test` with your tailnet hostname:

```bash
claude mcp add --transport http --client-id mcp-cli --callback-port 8765 \
  homelab-dns https://homelab.example.test:8445/mcp
```

## Setup order

1. Seal the identity and MCP secrets (writes `secrets/sealed-identity/` and
   `secrets/sealed-mcp/`; never commit or print the real hostname):

   ```bash
   WITH_IDENTITY=1 PUBLIC_HOST=homelab.example.test make seal-secrets
   ```

2. Commit and push the SealedSecret files from `secrets/sealed-identity/` and
   `secrets/sealed-mcp/` to the `homelab` branch before syncing.
3. Sync the `ai-identity` (wave 0) and `ai-mcp` (wave 1) ArgoCD Applications
   from `gitops-homelab-cloud/`. The waves order the Applications without waiting
   for Keycloak to become ready. If agentgateway cannot fetch the signing keys
   (JWKS) at startup, it exits. Kubernetes restarts it until Keycloak serves the keys.
4. Provision the demo users and confidential test clients in the `homelab` realm
   (writes `~/.config/secure-ai-gateway/mcp-oidc.env`, mode 600):

   ```bash
   make mcp-users
   ```

5. Install and start the two systemd user units on the homelab host:
   - `scripts/keycloak-port-forward.service` (`127.0.0.1:18444` → `svc/keycloak:8080` in `ai-identity`)
   - `scripts/agentgateway-port-forward.service` (`127.0.0.1:18445` → `svc/agentgateway:3000` in `ai-mcp`)
6. Publish both over Tailscale Serve on the tailnet only:
   - Port `8444`: mount **only** `/realms/homelab` and `/resources` to
     `http://127.0.0.1:18444` (never `/`, so Keycloak admin paths return 404).
   - Port `8445`: proxy to `http://127.0.0.1:18445`.

## Audit log in VictoriaLogs

agentgateway writes one JSON access log line per request to stdout with
`audit.username`, `audit.roles`, `audit.tool`, `audit.minutes` (`redacted` on
malformed arguments), `audit.decision` and `audit.reason` (`mcp.session.id` is
removed; tokens and headers are never logged). Query it in VictoriaLogs or
Grafana Explore:

```text
{namespace="ai-mcp", container="agentgateway"} "audit.tool":* | fields _time, audit.username, audit.roles, audit.tool, audit.minutes, audit.decision
```

## Verification output

<!-- BEGIN TEST-OUTPUT -->
```text
$ LIVE_PAUSE=1 make mcp-oidc-test
PASS  AC14 /admin/ returns 404
PASS  AC14 /realms/master returns 404
PASS  AC1 missing token returns 401
PASS  AC1 wrong audience returns 401
PASS  AC1 bad signature returns 401
PASS  AC1 wrong issuer (also bad signature) returns 401
PASS  AC1 no DNS calls
PASS  AC3 reader sees only read tools
PASS  AC7 no roles sees no tools
PASS  AC7 no roles denied blocking_status
PASS  AC7 no roles denied check_domain
PASS  AC7 no roles denied pause_blocking
PASS  AC7 no roles denied resume_blocking
PASS  AC7 no DNS calls
PASS  AC4 reader denied pause_blocking
PASS  AC4 reader denied resume_blocking
PASS  AC4 no DNS calls
PASS  AC4 blocking status unchanged
PASS  AC6 refused missing arguments
PASS  AC6 refused missing minutes
PASS  AC6 refused null
PASS  AC6 refused true
PASS  AC6 refused false
PASS  AC6 refused string
PASS  AC6 refused fraction
PASS  AC6 refused float
PASS  AC6 refused zero
PASS  AC6 refused negative
PASS  AC6 refused above limit
PASS  AC6 refused large integer
PASS  AC6 refused extra field
PASS  AC6 no DNS calls
PASS  AC1 expired token returns 401
PASS  AC1 expired token no DNS calls
PASS  AC5 no active pause
PASS  AC5 ad blocked before pause
PASS  AC5 operator pauses for one minute
PASS  AC5 only pro and supplemental paused
PASS  AC5 ad allowed during pause
PASS  AC5 second pause refused
PASS  AC5 ad blocked again within 90 seconds
PASS  AC5 blocking enabled on exit
PASS  AC8 allowed audit record
PASS  AC8 refused audit record
PASS  AC8 no token, secret or malformed marker
PASS  AC8 VictoriaLogs query
```
<!-- END TEST-OUTPUT -->

## Rollback

Remove `ai-identity.yaml` and `ai-mcp.yaml` from `gitops-homelab-cloud/` in git
(otherwise the parent Application recreates them; ArgoCD then prunes both
namespaces and the identity database), disable Tailscale Serve on ports `8444` and `8445`, stop the two
systemd user units, and revert the Blocky NetworkPolicy change in
`homelab-apps`. Nothing existing depends on the new components.

## Limits

- Expired tokens have about 60 s of clock leeway before agentgateway returns 401.
- An `operator` can chain another 1–15 min pause once the previous pause expires.
- Exposure uses loopback `kubectl port-forward` and one replica per workload (no HA).
- Keycloak imports the realm only when the `homelab` realm does not exist; later realm changes
  need `kcadm.sh` or a database reset.
- The `ai-identity` Postgres database is not in the nightly backup; recovery is
  re-importing the realm and re-running `make mcp-users`.
