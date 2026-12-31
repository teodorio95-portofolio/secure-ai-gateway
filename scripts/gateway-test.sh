#!/usr/bin/env bash
# End-to-end checks against the LiteLLM gateway through a port-forward.
# Keys are read from the cluster into variables and never printed; the
# temporary keys this script creates are deleted on exit.
#
# PROFILE=local (default): the keyless lab, paid aliases fall back to Ollama.
# PROFILE=cloud: provider APIs only (gitops-cloud/). Chat checks limit
# output to 16 tokens, so a full run costs a fraction of a cent.
#
# Chat calls send "user": "gateway-test". The UI log search matches exact IDs,
# not key aliases, so search for gateway-test there to find them.
set -uo pipefail

PROFILE="${PROFILE:-local}"
case "$PROFILE" in
  local) OPEN=local ;;  # the alias the agent key may call
  cloud) OPEN=cheap ;;
  *) echo "PROFILE must be local or cloud" >&2; exit 2 ;;
esac

NS="${NS:-ai-gateway}"
PORT="${PORT:-4000}"
URL="http://127.0.0.1:${PORT}"
FAILED=0
END_USER=gateway-test

secret() { kubectl -n "$1" get secret "$2" -o jsonpath="{.data.$3}" | base64 -d; }
MASTER=$(secret "$NS" litellm-masterkey masterkey)
AGENT=$(secret ai-agents agent-virtual-key api-key)

kubectl -n "$NS" port-forward svc/litellm "${PORT}:4000" >/dev/null 2>&1 &
PF=$!
TMP_KEYS=()
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  for k in ${TMP_KEYS[@]+"${TMP_KEYS[@]}"}; do
    curl -s -o /dev/null -X POST "$URL/key/delete" -H "Authorization: Bearer $MASTER" \
      -H 'Content-Type: application/json' -d "{\"keys\": [\"$k\"]}"
  done
  kill "$PF" 2>/dev/null
  [[ -z "${PX:-}" ]] || kill "$PX" 2>/dev/null
  [[ -z "${GR:-}" ]] || rm -rf "$GR"
}
trap cleanup EXIT
for _ in $(seq 1 30); do curl -s -o /dev/null "$URL/health/liveliness" && break; sleep 1; done

# chat <key> <model>: prints HTTP status, response model/error, fallback count,
# and the served deployment ID reported by LiteLLM.
chat() {
  # A header that is harmless when there is no key (bash 3.2 + set -u dislikes
  # empty arrays).
  local auth="X-No-Key: 1"
  [[ -n "$1" ]] && auth="Authorization: Bearer $1"
  curl -s -o /tmp/gw-body.$$ -D /tmp/gw-head.$$ -w '%{http_code}' "$URL/v1/chat/completions" \
    -H "$auth" -H 'Content-Type: application/json' \
    -d "{\"model\": \"$2\", \"user\": \"$END_USER\", \"max_tokens\": 16, \"messages\": [{\"role\": \"user\", \"content\": \"Say pong.\"}]}" \
    >/tmp/gw-code.$$
  local served fb deployment_id
  served=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("model") or (d.get("error") or {}).get("type") or "-")' /tmp/gw-body.$$ 2>/dev/null || echo -)
  fb=$(awk 'tolower($1) == "x-litellm-attempted-fallbacks:" {sub(/\r$/, "", $2); print $2; exit}' /tmp/gw-head.$$)
  deployment_id=$(awk 'tolower($1) == "x-litellm-model-id:" {sub(/\r$/, "", $2); print $2; exit}' /tmp/gw-head.$$)
  echo "$(cat /tmp/gw-code.$$) ${served} ${fb:-0} ${deployment_id:--}"
  rm -f /tmp/gw-body.$$ /tmp/gw-head.$$ /tmp/gw-code.$$
}

# new_key <team alias> <json extras>: creates a temporary key, prints it.
new_key() {
  local team_id key
  team_id=$(curl -s "$URL/team/list" -H "Authorization: Bearer $MASTER" |
    python3 -c 'import json,sys; print(next(t["team_id"] for t in json.load(sys.stdin) if t["team_alias"]==sys.argv[1]))' "$1")
  key=$(curl -s -X POST "$URL/key/generate" -H "Authorization: Bearer $MASTER" -H 'Content-Type: application/json' \
    -d "{\"team_id\": \"$team_id\", \"key_alias\": \"gateway-test-$RANDOM\", $2}" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
  echo "$key"
}

check() { # check <name> <condition result 0/1> <detail>
  if [[ "$2" == 0 ]]; then printf "PASS  %-48s %s\n" "$1" "$3"; else printf "FAIL  %-48s %s\n" "$1" "$3"; FAILED=1; fi
}

r=$(chat "" "$OPEN")
result=0; [[ ${r%% *} == 401 ]] || result=1; check "no key -> 401" "$result" "($r)"

r=$(chat "$AGENT" "$OPEN")
if [[ $PROFILE == cloud ]]; then
  read -r code served fb deployment_id <<<"$r"
  result=0; [[ $code == 200 && $fb == 0 ]] || result=1; check "agent key, model cheap -> 200, no fallback" "$result" "($r)"
else
  result=0; [[ ${r%% *} == 200 ]] || result=1; check "agent key, model $OPEN -> 200" "$result" "($r)"
fi

r=$(chat "$AGENT" default)
result=0; [[ ${r%% *} =~ ^(401|403)$ ]] || result=1; check "agent key, model default -> denied (team scope)" "$result" "($r)"

if [[ $PROFILE == local ]]; then
  PAID=$(new_key team-payments '"models": ["default", "cheap", "local"]')
  TMP_KEYS+=("$PAID")
  r=$(chat "$PAID" default)
  read -r code served fb deployment_id <<<"$r"
  result=0; [[ $code == 200 && $served == *qwen* ]] || result=1; check "paid alias, no provider key -> served by local" "$result" "($r)"
else
  # The master sees every alias; the agent's model scope cannot hide local.
  if models=$(curl -sf "$URL/v1/models" -H "Authorization: Bearer $MASTER") &&
     python3 -c 'import json,sys; sys.exit(any(m["id"] == "local" for m in json.load(sys.stdin)["data"]))' <<<"$models"; then
    check "model local -> absent (no in-cluster model)" 0 ""
  else
    check "model local -> absent (no in-cluster model)" 1 "(inventory failed or local exists)"
  fi
  # LiteLLM can echo the requested alias in the body. The response header
  # identifies the serving deployment, which /v1/model/info maps to an alias
  # and a provider-qualified model.
  if inventory=$(curl -sf "$URL/v1/model/info" -H "Authorization: Bearer $MASTER"); then
    ENGINEERING=$(new_key team-engineering '"models": ["default", "opus", "haiku", "fable", "cheap"], "max_budget": 0.01')
    DEEPSEEK=$(new_key team-security '"models": ["deepseek"], "max_budget": 0.01')
    TMP_KEYS+=("$ENGINEERING" "$DEEPSEEK")
    while read -r alias expected; do
      key=$ENGINEERING
      [[ $alias == deepseek ]] && key=$DEEPSEEK
      r=$(chat "$key" "$alias")
      read -r code served fb deployment_id <<<"$r"
      actual=$(python3 -c '
import json
import sys

deployment = next((entry for entry in json.load(sys.stdin)["data"]
                   if str(entry["model_info"]["id"]) == sys.argv[1]), None)
if deployment:
    print(deployment["model_name"], deployment["litellm_params"]["model"])
' "$deployment_id" <<<"$inventory") || actual=""
      result=0
      [[ $code == 200 && $fb == 0 && $actual == "$alias $expected" ]] || result=1
      check "cloud alias $alias -> $expected" "$result" "($r; deployment: ${actual:-unknown})"
    done <<'MODELS'
default anthropic/claude-sonnet-5-5
opus anthropic/claude-opus-5-5
haiku anthropic/claude-haiku-5-5
fable anthropic/claude-fable-5-2
cheap openai/gpt-6-luna
deepseek deepseek/deepseek-flash
MODELS
  else
    check "cloud deployment inventory" 1 "(GET /v1/model/info failed)"
  fi
fi

TINY=$(new_key team-payments "\"models\": [\"$OPEN\"], \"max_budget\": 0.000001")
TMP_KEYS+=("$TINY")
r1=$(chat "$TINY" "$OPEN")
r2=""
for _ in $(seq 1 10); do # spend is written asynchronously
  sleep 3
  r2=$(chat "$TINY" "$OPEN")
  [[ ${r2%% *} != 200 ]] && break
done
# LiteLLM answers HTTP 422 with error.type "budget_exceeded".
result=0; [[ ${r1%% *} == 200 && $r2 == *budget_exceeded* ]] || result=1; check "tiny budget -> first ok, then budget exceeded" "$result" "($r1 | $r2)"

# --- Content guardrails -----------------------------------------------------
# Synthetic values, built here. SECRET and MAIL must appear in no log.
RUN=$(python3 -c 'import secrets, string
print("".join(secrets.choice(string.ascii_uppercase + string.digits) for _ in range(16)))')
SECRET="AKIA${RUN}"
MAIL="guardrail-${RUN}@example.test"
GR=$(mktemp -d)
# A minute back, in case this clock runs ahead of the cluster's.
SINCE=$(python3 -c 'from datetime import datetime, timedelta, timezone
print((datetime.now(timezone.utc) - timedelta(seconds=60)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
CALL_ID=""

# gpost <key header> <path> <body>: prints the HTTP code, sets CALL_ID; the
# body is in $GR/body.
gpost() {
  CODE=$(printf 'header = "%s"\n' "$1" | curl -s --max-time 90 --config - -o "$GR/body" -D "$GR/head" \
    -w '%{http_code}' "$URL$2" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -d "$3")
  CALL_ID=$(awk 'tolower($1) == "x-litellm-call-id:" {sub(/\r$/, "", $2); print $2; exit}' "$GR/head")
}

# spend_row <call id>: waits for the row (written asynchronously), prints it as JSON.
spend_row() {
  local row=""
  [[ "$1" =~ ^[0-9a-f-]{36}$ ]] || return 1
  for _ in $(seq 1 15); do
    row=$(kubectl -n "$NS" exec postgres-0 -- psql -U litellm -d litellm -Atc \
      "select row_to_json(s) from \"LiteLLM_SpendLogs\" s where litellm_call_id = '$1' limit 1" 2>/dev/null)
    [[ -n "$row" ]] && { printf '%s\n' "$row"; return 0; }
    sleep 2
  done
  return 1
}

GKEY=$(new_key team-payments "\"models\": [\"$OPEN\"], \"max_budget\": 0.01")
TMP_KEYS+=("$GKEY")

gpost "Authorization: Bearer $GKEY" /v1/chat/completions \
  "{\"model\": \"$OPEN\", \"user\": \"$END_USER\", \"max_tokens\": 16, \"messages\": [{\"role\": \"user\", \"content\": \"debug $SECRET\"}]}"
BLOCKED=$CALL_ID
result=0; [[ $CODE == 400 ]] && grep -q aws_access_key "$GR/body" || result=1
check "fake AWS key -> 400, pattern named" "$result" "($CODE)"

spend_row "$BLOCKED" >"$GR/blocked.json"
detail=$(python3 - "$GR/blocked.json" "$END_USER" 2>&1 <<'PY'
import json, sys
try:
    row = json.load(open(sys.argv[1]))
except ValueError:
    sys.exit("no spend-log row")
meta = row["metadata"]
alias = meta.get("user_api_key_alias") or ""
rails = [g.get("guardrail_name") for g in meta.get("guardrail_information") or []]
print(f"key={alias or '-'} team={'set' if row['team_id'] else '-'} user={row['end_user'] or '-'} status={row['status']} guardrail={rails}")
sys.exit(not (alias.startswith("gateway-test-") and row["team_id"] and row["startTime"]
              and row["end_user"] == sys.argv[2]
              and row["status"] == "failure" and "secrets-input" in rails))
PY
); check "refusal in spend log: key, team, user, guardrail" "$?" "(${detail:-no spend-log row})"

gpost "Authorization: Bearer $GKEY" /v1/chat/completions \
  "{\"model\": \"$OPEN\", \"user\": \"$END_USER\", \"max_tokens\": 64, \"messages\": [{\"role\": \"user\", \"content\": \"Repeat this text exactly: $MAIL\"}]}"
spend_row "$CALL_ID" >"$GR/masked.json"
# The model may not repeat the text, so the guardrail's own count is the proof.
masked=$(python3 - "$GR/masked.json" <<'PY' 2>/dev/null || echo 0
import json, sys
rails = json.load(open(sys.argv[1]))["metadata"].get("guardrail_information") or []
print(sum(sum((g.get("masked_entity_count") or {}).values())
          for g in rails if g.get("guardrail_name") == "secrets-input"))
PY
)
result=0; [[ $CODE == 200 && $masked -ge 1 ]] && ! grep -q "$RUN" "$GR/body" || result=1
check "email in prompt -> 200, masked" "$result" "($CODE, $masked masked)"

# The same secret through the MCP gateway, as a tool argument.
gpost "x-litellm-api-key: Bearer $AGENT" /mcp/ \
  "{\"jsonrpc\": \"2.0\", \"id\": 1, \"method\": \"tools/call\", \"params\": {\"name\": \"support-mcp_lookup_ticket\", \"arguments\": {\"ticket_id\": \"$SECRET\"}}}"
result=0; grep -q aws_access_key "$GR/body" && grep -qE '"isError": *true|"error"' "$GR/body" || result=1
check "fake AWS key as MCP argument -> refused" "$result" "($CODE)"

# No sink may hold the originals. Each search first proves that the test calls
# reached that sink, or an empty result would prove nothing.
for _ in $(seq 1 15); do
  kubectl -n "$NS" exec postgres-0 -- psql -U litellm -d litellm -Atc \
    "select row_to_json(s) from \"LiteLLM_SpendLogs\" s where \"startTime\" >= '$SINCE'" >"$GR/spend.txt" 2>/dev/null
  grep -q lookup_ticket "$GR/spend.txt" && break
  sleep 2
done
result=0; [[ -s "$GR/blocked.json" && -s "$GR/masked.json" ]] &&
  grep -q lookup_ticket "$GR/spend.txt" &&
  ! grep -q "$RUN" "$GR/spend.txt" || result=1
check "spend log holds no original value" "$result" "($(wc -l <"$GR/spend.txt" | tr -d ' ') rows)"

PHOENIX=$(secret ai-observability phoenix-secret PHOENIX_ADMIN_SECRET)
kubectl -n ai-observability port-forward svc/phoenix-svc 16006:6006 >/dev/null 2>&1 &
PX=$!
spans=0
for _ in $(seq 1 15); do
  sleep 2
  printf 'header = "Authorization: Bearer %s"\n' "$PHOENIX" | curl -s --max-time 15 --config - -G \
    "http://127.0.0.1:16006/v1/projects/secure-ai-gateway/spans" \
    --data-urlencode "start_time=$SINCE" -d limit=1000 -o "$GR/spans.json"
  spans=$(python3 - "$GR"/{spans,blocked,masked}.json <<'PY' 2>/dev/null || echo 0
import json, sys
spans, blocked, masked = (json.load(open(path)) for path in sys.argv[1:])
text = json.dumps(spans["data"])
# The refusal, the masked call and the MCP call must all be there.
seen = all(any(row.get(k) and row[k] in text for k in ("session_id", "request_id"))
           for row in (blocked, masked))
print(len(spans["data"]) if seen and "lookup_ticket" in text else 0)
PY
  )
  [[ $spans -gt 0 ]] && break
done
result=0; [[ $spans -gt 0 ]] && ! grep -q "$RUN" "$GR/spans.json" || result=1
check "Phoenix traces hold no original value" "$result" "($spans spans)"

kubectl -n "$NS" logs -l app.kubernetes.io/name=litellm,ai.role=gateway --all-containers --tail=-1 \
  --since-time="$SINCE" >"$GR/pod.log" 2>/dev/null
result=0; grep -q "aws_access_key" "$GR/pod.log" && ! grep -q "$RUN" "$GR/pod.log" || result=1
check "pod log records the refusal, not the value" "$result" "($(wc -l <"$GR/pod.log" | tr -d ' ') lines)"

# --- MCP access --------------------------------------------------------------
# MCP access needs an explicit grant on the key, even inside a granted team.
# mcp_result <list|call>: reads $GR/body (JSON or SSE), prints what it proves:
# granted, denied or unclear.
mcp_result() {
  python3 - "$GR/body" "$1" <<'PY' 2>/dev/null || echo unclear
import json, sys
raw = open(sys.argv[1]).read()
if "refunds-pending" in raw:  # the ticket's runbook: the tool ran
    sys.exit(print("granted"))
lines = [line[5:] for line in raw.splitlines() if line.startswith("data:")]
body = next(d for d in map(json.loads, lines or [raw]) if "result" in d or "error" in d)
result = body.get("result") or {}
if sys.argv[2] == "list":
    names = [tool["name"] for tool in result["tools"]]  # an error is no list: unclear
    print("granted" if any("lookup_ticket" in n or "get_runbook" in n for n in names) else "denied")
else:
    print("denied" if "error" in body or result.get("isError") else "unclear")
PY
}

MCP_LIST='{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}'
MCP_CALL='{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "support-mcp_lookup_ticket", "arguments": {"ticket_id": "TCK-1003"}}}'
NOGRANT=$(new_key team-support "\"models\": [\"$OPEN\"], \"max_budget\": 0.01")
TMP_KEYS+=("$NOGRANT")
# The granted key shows that the MCP path works. A missing or invalid key gets
# a 401, which says nothing about grants, so only an answer with 200 counts.
while IFS='|' read -r want key name; do
  gpost "x-litellm-api-key: Bearer $key" /mcp/ "$MCP_LIST"
  listed="$(mcp_result list) $CODE"
  gpost "x-litellm-api-key: Bearer $key" /mcp/ "$MCP_CALL"
  called="$(mcp_result call) $CODE"
  result=0; [[ -n $key && $listed == "$want 200" && $called == "$want 200" ]] || result=1
  check "MCP, $name -> $want" "$result" "(list: $listed, call: $called)"
done <<KEYS
granted|$AGENT|agent key
denied|$NOGRANT|same team, key without grant
denied|$GKEY|other team
KEYS

exit "$FAILED"
