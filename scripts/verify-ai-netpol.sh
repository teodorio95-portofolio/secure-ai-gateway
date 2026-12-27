#!/usr/bin/env bash
# Prove the AI network cage with throwaway curl pods that carry the same
# labels as the real workloads, so the same CiliumNetworkPolicies apply.
# Each line: what was tried, what we expect, what happened.
#
# PROFILE=cloud: no ai-models zone; the gateway must reach all three provider
# APIs. Both profiles route MCP through the gateway.
set -uo pipefail

PROFILE="${PROFILE:-local}"
case "$PROFILE" in
  local|cloud) ;;
  *) echo "PROFILE must be local or cloud" >&2; exit 2 ;;
esac

IMAGE="curlimages/curl:8.23.0@sha256:11e64e28c5f58c8d93ee95fcf22ac055f48b0bc440e0ce7d8013bbb5ad6aa8ac"
FAILED=0

# probe <namespace> <labels> <url>: prints the HTTP status, or 000 if it never connected.
probe() {
  local ns=$1 labels=$2 url=$3
  local overrides
  overrides=$(cat <<EOF
{"spec": {
  "automountServiceAccountToken": false,
  "securityContext": {"runAsNonRoot": true, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
  "containers": [{
    "name": "probe", "image": "$IMAGE",
    "args": ["-s", "-k", "-o", "/dev/null", "-m", "6", "-w", "%{http_code}", "$url"],
    "securityContext": {"allowPrivilegeEscalation": false, "readOnlyRootFilesystem": true,
                        "capabilities": {"drop": ["ALL"]}},
    "resources": {"limits": {"cpu": "100m", "memory": "64Mi"}}
  }]
}}
EOF
)
  kubectl -n "$ns" run "netpol-probe-$RANDOM" --rm -i --restart=Never --quiet \
    --image="$IMAGE" --labels="$labels" --overrides="$overrides" 2>/dev/null | grep -oE '[0-9]{3}' | tail -1
}

# check <description> <namespace> <labels> <url> <BLOCKED|REACHABLE> [require-status]
check() {
  local code got
  code=$(probe "$2" "$3" "$4")
  if [[ -z "$code" && ${6:-} == require-status ]]; then
    got=ERROR
  elif [[ -z "$code" || "$code" == 000 ]]; then
    got=BLOCKED
  else
    got=REACHABLE
  fi
  if [[ "$got" == "$5" ]]; then printf "PASS  "; else printf "FAIL  "; FAILED=1; fi
  printf "%-42s expected %-9s got %-9s (http %s)\n" "$1" "$5" "$got" "${code:-none}"
}

AGENT="ai.role=agent"
GATEWAY="app.kubernetes.io/name=litellm,ai.role=gateway"
MCP_URL="http://mcp-server.ai-agents.svc.cluster.local:8000/mcp"

check "agent -> MCP directly (:8000)"         ai-agents  "$AGENT"   "$MCP_URL" BLOCKED
check "gateway -> MCP (:8000)"                ai-gateway "$GATEWAY" "$MCP_URL" REACHABLE
check "agent -> internet (example.com)"        ai-agents  "$AGENT"   https://example.com BLOCKED
check "agent -> gateway (LiteLLM :4000)"       ai-agents  "$AGENT"   http://litellm.ai-gateway.svc.cluster.local:4000/health/liveliness REACHABLE
check "agent -> Kubernetes API"                ai-agents  "$AGENT"   https://kubernetes.default.svc/version BLOCKED
check "gateway -> api.anthropic.com (allowed)" ai-gateway "$GATEWAY" https://api.anthropic.com/ REACHABLE
check "gateway -> example.com (not allowed)"   ai-gateway "$GATEWAY" https://example.com BLOCKED
if [[ "$PROFILE" == cloud ]]; then
  check "gateway -> api.openai.com (allowed)"    ai-gateway "$GATEWAY" https://api.openai.com/ REACHABLE
  check "gateway -> api.deepseek.com (allowed)"  ai-gateway "$GATEWAY" https://api.deepseek.com/ REACHABLE
  check "gateway -> Gemini API (no longer allowed)" ai-gateway "$GATEWAY" https://generativelanguage.googleapis.com/ BLOCKED
else
  check "agent -> Ollama directly (bypass)"       ai-agents  "$AGENT"   http://ollama.ai-models.svc.cluster.local:11434/ BLOCKED
  check "models zone -> internet (ollama.com)"   ai-models  "ai.role=netpol-probe" https://ollama.com BLOCKED
fi

# Only probe the OIDC paths when the optional namespace is installed.
if ! mcp_namespace=$(kubectl get namespace ai-mcp --ignore-not-found -o name); then
  exit 1
fi
if [[ "$mcp_namespace" == namespace/ai-mcp ]]; then
  # A failed pod launch is not evidence that the policy blocked a connection.
  PROBE="ai.role=netpol-probe"
  check "ai-mcp probe -> dns-mcp (:8080)" ai-mcp "$PROBE" \
    http://dns-mcp.ai-mcp.svc.cluster.local:8080/mcp BLOCKED require-status
  check "ai-mcp probe -> Blocky (:4000)" ai-mcp "$PROBE" \
    http://blocky-admin.dns-adblock.svc.cluster.local:4000/api/blocking/status BLOCKED require-status
  check "agent -> Keycloak (:8080)" ai-agents "$AGENT" \
    http://keycloak.ai-identity.svc.cluster.local:8080/realms/homelab BLOCKED require-status
  check "agent -> agentgateway (:3000)" ai-agents "$AGENT" \
    http://agentgateway.ai-mcp.svc.cluster.local:3000/mcp BLOCKED require-status
fi

exit "$FAILED"
