#!/usr/bin/env sh
# Smoke test for the gateway. Needs the stack running (docker compose up -d).
#
#   ./test.sh              # against a real GreenNode key
#   TEST_STUB=1 ./test.sh  # against tests/upstream_stub.py (CI)
set -eu

BASE="${LITELLM_BASE_URL:-http://127.0.0.1:4000}"
ENV_FILE="${ENV_FILE:-.env}"
STUB="${TEST_STUB:-0}"

say() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }

json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

[ -f "$ENV_FILE" ] || fail "missing $ENV_FILE (cp example.env .env)"

MASTER_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$ENV_FILE" | tail -1)"
[ -n "$MASTER_KEY" ] || fail "LITELLM_MASTER_KEY is empty in $ENV_FILE"

# ── 1. The gateway is up ─────────────────────────────────────────────────────
i=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE/health/liveliness" || true)" = "200" ]; do
  i=$((i + 1))
  [ "$i" -lt 60 ] || fail "gateway did not become healthy at $BASE"
  sleep 2
done
say "health: $BASE/health/liveliness"

# ── 2. Unauthenticated calls are rejected ────────────────────────────────────
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen/qwen3.8-flash","messages":[{"role":"user","content":"hi"}]}')"
[ "$code" = "401" ] || fail "unauthenticated call returned $code, expected 401"
say "auth: unauthenticated call -> 401"

# ── 3. Create a virtual key with a budget ───────────────────────────────────
KEY="$(curl -sS -X POST "$BASE/key/generate" \
  -H "Authorization: Bearer $MASTER_KEY" -H 'Content-Type: application/json' \
  -d '{"models":["qwen/qwen3.8-flash","qwen/qwen3.8-max","deepseek/deepseek-v4.1-flash","z-ai/glm-5.3","kimi/kimi-k2.7-code","baai/bge-m3"],"max_budget":5,"budget_duration":"30d","key_alias":"smoke-test"}' \
  | json 'd["key"]')"
case "$KEY" in sk-*) ;; *) fail "key generation returned '$KEY'" ;; esac
say "keys: created a virtual key (max_budget 5, 30d)"

# ── 4. Chat completion through the gateway ──────────────────────────────────
CHAT="$(curl -sS -X POST "$BASE/v1/chat/completions" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"qwen/qwen3.8-flash","messages":[{"role":"user","content":"Reply with the single word: pong"}]}')"
CONTENT="$(printf '%s' "$CHAT" | json 'd["choices"][0]["message"]["content"]')"
[ -n "$CONTENT" ] || fail "empty chat completion: $CHAT"
say "chat: qwen/qwen3.8-flash -> ${CONTENT}"

if [ "$STUB" = "1" ]; then
  # ── 5. Fallback: the stub fails qwen/qwen3.8-flash on purpose ────────────
  USED="$(printf '%s' "$CHAT" | json 'd["model"]')"
  [ "$USED" = "deepseek/deepseek-v4.1-flash" ] \
    || fail "fallback did not engage (response model: $USED)"
  say "routing: fallback qwen/qwen3.8-flash -> $USED"
fi

# ── 6. Embeddings ──────────────────────────────────────────────────────────
EMB="$(curl -sS -X POST "$BASE/v1/embeddings" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -d '{"model":"baai/bge-m3","input":["hello","world"]}')"
COUNT="$(printf '%s' "$EMB" | json 'len(d["data"])')"
[ "$COUNT" = "2" ] || fail "expected 2 embeddings, got $COUNT: $EMB"
say "embeddings: baai/bge-m3 -> 2 vectors"

# ── 7. Model catalog and key accounting ────────────────────────────────────
MODELS="$(curl -sS "$BASE/v1/models" -H "Authorization: Bearer $KEY" | json 'len(d["data"])')"
[ "$MODELS" -ge 6 ] || fail "expected at least 6 models, got $MODELS"
say "models: $MODELS available"

INFO="$(curl -sS "$BASE/key/info?key=$KEY" -H "Authorization: Bearer $MASTER_KEY")"
ALIAS="$(printf '%s' "$INFO" | json 'd["info"]["key_alias"]')"
[ "$ALIAS" = "smoke-test" ] || fail "key/info returned '$ALIAS': $INFO"
say "spend: key/info tracks the key (alias: $ALIAS)"

# ── 8. Clean up ────────────────────────────────────────────────────────────
curl -sS -X POST "$BASE/key/delete" \
  -H "Authorization: Bearer $MASTER_KEY" -H 'Content-Type: application/json' \
  -d "{\"keys\":[\"$KEY\"]}" >/dev/null
say "cleanup: virtual key deleted"

printf '\nall checks passed\n'
