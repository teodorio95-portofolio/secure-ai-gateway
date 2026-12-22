#!/usr/bin/env bash
# End-to-end checks against the LiteLLM gateway through a port-forward.
# Keys are read from the cluster into variables and never printed; the
# temporary keys this script creates are deleted on exit.
#
# PROFILE=local (default): the keyless lab, paid aliases fall back to Ollama.
# PROFILE=cloud: provider APIs only (gitops-cloud/). Chat checks limit
# output to 16 tokens, so a full run costs a fraction of a cent.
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
}
trap cleanup EXIT
for _ in $(seq 1 30); do curl -s -o /dev/null "$URL/health/liveliness" && break; sleep 1; done

# chat <key> <model>: prints "<http status> <served model or error type> <attempted fallbacks>"
chat() {
  # A header that is harmless when there is no key (bash 3.2 + set -u dislikes
  # empty arrays).
  local auth="X-No-Key: 1"
  [[ -n "$1" ]] && auth="Authorization: Bearer $1"
  curl -s -o /tmp/gw-body.$$ -D /tmp/gw-head.$$ -w '%{http_code}' "$URL/v1/chat/completions" \
    -H "$auth" -H 'Content-Type: application/json' \
    -d "{\"model\": \"$2\", \"max_tokens\": 16, \"messages\": [{\"role\": \"user\", \"content\": \"Say pong.\"}]}" \
    >/tmp/gw-code.$$
  local served fb
  served=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("model") or (d.get("error") or {}).get("type") or "-")' /tmp/gw-body.$$ 2>/dev/null || echo -)
  fb=$(grep -i '^x-litellm-attempted-fallbacks:' /tmp/gw-head.$$ | tr -d '\r' | awk '{print $2}')
  echo "$(cat /tmp/gw-code.$$) ${served} ${fb:-0}"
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
  read -r code served fb <<<"$r"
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
  read -r code served fb <<<"$r"
  result=0; [[ $code == 200 && $served == *qwen* ]] || result=1; check "paid alias, no provider key -> served by local" "$result" "($r)"
else
  # The master sees every alias; the agent's model scope cannot hide local.
  if models=$(curl -sf "$URL/v1/models" -H "Authorization: Bearer $MASTER") &&
     python3 -c 'import json,sys; sys.exit(any(m["id"] == "local" for m in json.load(sys.stdin)["data"]))' <<<"$models"; then
    check "model local -> absent (no in-cluster model)" 0 ""
  else
    check "model local -> absent (no in-cluster model)" 1 "(inventory failed or local exists)"
  fi
  DEEPSEEK=$(new_key team-security '"models": ["deepseek"], "max_budget": 0.01')
  TMP_KEYS+=("$DEEPSEEK")
  r=$(chat "$DEEPSEEK" deepseek)
  read -r code served fb <<<"$r"
  result=0; [[ $code == 200 && $fb == 0 && $served == *deepseek* ]] || result=1; check "team-security key, model deepseek -> 200, no fallback" "$result" "($r)"
  ANTHROPIC=$(new_key team-payments '"models": ["default"], "max_budget": 0.01')
  TMP_KEYS+=("$ANTHROPIC")
  r=$(chat "$ANTHROPIC" default)
  read -r code served fb <<<"$r"
  result=0; [[ $code == 200 && $fb == 0 && $served == *claude* ]] || result=1; check "team-payments key, model default -> 200, no fallback" "$result" "($r)"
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

exit "$FAILED"
