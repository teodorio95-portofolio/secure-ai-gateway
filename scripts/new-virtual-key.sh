#!/usr/bin/env bash
# Create a LiteLLM virtual key for a client outside the cluster (e.g. the
# ai-security-lab scanners) and write it to a 0600 env file. The key is never
# printed and never stored in git; the master key is read into a variable only.
#
#   TEAM=team-security ALIAS=security-scanner MODELS="cheap gemini" ./scripts/new-virtual-key.sh
#
# Output: ~/.config/secure-ai-gateway/<ALIAS>.env with OPENAI_BASE_URL and
# OPENAI_API_KEY, the names every OpenAI-compatible client reads. The URL is
# the port-forward of `make gateway-ui` (the gateway has no other listener).
# An existing env file is kept; delete it (and the key, see below) to rotate.
set -euo pipefail

NS="${NS:-ai-gateway}"
PORT="${PORT:-4000}"
TEAM="${TEAM:-team-security}"
ALIAS="${ALIAS:-security-scanner}"
MODELS="${MODELS:-cheap gemini}"
MAX_BUDGET="${MAX_BUDGET:-2.0}"
DIR="${KEY_DIR:-$HOME/.config/secure-ai-gateway}"
OUT="$DIR/$ALIAS.env"
URL="http://127.0.0.1:${PORT}"

if [[ -f "$OUT" ]]; then
  echo "kept    $OUT (delete it to create a new key)"
  exit 0
fi

MASTER=$(kubectl -n "$NS" get secret litellm-masterkey -o jsonpath='{.data.masterkey}' | base64 -d)
kubectl -n "$NS" port-forward svc/litellm "${PORT}:4000" >/dev/null 2>&1 &
PF=$!
trap 'kill "$PF" 2>/dev/null' EXIT
for _ in $(seq 1 30); do curl -s -o /dev/null "$URL/health/liveliness" && break; sleep 1; done

# The master key travels in a header file (process substitution), not argv.
auth() { printf 'Authorization: Bearer %s\n' "$MASTER"; }
team_id=$(curl -sf "$URL/team/list" -H @<(auth) |
  python3 -c 'import json,sys; print(next(t["team_id"] for t in json.load(sys.stdin) if t["team_alias"]==sys.argv[1]))' "$TEAM")
body=$(python3 -c 'import json,sys; print(json.dumps({"team_id": sys.argv[1], "key_alias": sys.argv[2],
  "models": sys.argv[3].split(), "max_budget": float(sys.argv[4])}))' "$team_id" "$ALIAS" "$MODELS" "$MAX_BUDGET")

mkdir -p "$DIR"
chmod 700 "$DIR"
(
  umask 077
  curl -sf -X POST "$URL/key/generate" -H @<(auth) -H 'Content-Type: application/json' -d "$body" |
    python3 -c 'import json,sys; k=json.load(sys.stdin)["key"]; print(f"OPENAI_BASE_URL={sys.argv[1]}/v1\nOPENAI_API_KEY={k}")' "$URL" >"$OUT.tmp"
  mv "$OUT.tmp" "$OUT"
)
echo "created $OUT (team $TEAM, models: $MODELS, budget \$$MAX_BUDGET)"
echo "revoke: make gateway-ui, then /key/delete with key_aliases [\"$ALIAS\"] (admin UI → Virtual Keys)"
