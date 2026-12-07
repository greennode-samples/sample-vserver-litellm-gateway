#!/usr/bin/env sh
# Verify the multi-provider config (config.providers.yaml): every configured
# provider is reachable through the gateway, and the cross-provider fallback
# works.
#
#   LITELLM_CONFIG=config.providers.yaml docker compose up -d --wait
#   TEST_STUB=1 ./test-providers.sh     # against tests/upstream_stub.py
#   ./test-providers.sh                  # against the real providers
set -eu

BASE="${LITELLM_BASE_URL:-http://127.0.0.1:4000}"
ENV_FILE="${ENV_FILE:-.env}"
STUB="${TEST_STUB:-0}"

say() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

[ -f "$ENV_FILE" ] || fail "missing $ENV_FILE"
MASTER_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$ENV_FILE" | tail -1)"
[ -n "$MASTER_KEY" ] || fail "LITELLM_MASTER_KEY is empty"

i=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE/health/liveliness" || true)" = "200" ]; do
  i=$((i + 1)); [ "$i" -lt 60 ] || fail "gateway not healthy at $BASE"; sleep 2
done
say "health: $BASE"

MODELS="openai/gpt-6.2-sol anthropic/claude-sonnet-5-5 anthropic/claude-haiku-5-5 gemini/gemini-4-neon gemini/gemini-4-hydrogen openrouter/openai/gpt-6.2-sol deepseek/deepseek-chat groq/openai/gpt-oss-120b qwen/qwen3.8-flash selfhosted/qwen3.8-27b"
# gpt-6.2-astra and its MaaS fallback are only used for the failover check,
# not for the happy-path loop.
ALLOWED_JSON="$(printf '%s openai/gpt-6.2-astra qwen/qwen3.8-max deepseek/deepseek-v4.1-flash' "$MODELS" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().split()))')"

KEY="$(curl -sS -X POST "$BASE/key/generate" \
  -H "Authorization: Bearer $MASTER_KEY" -H 'Content-Type: application/json' \
  -d "{\"models\":$ALLOWED_JSON,\"max_budget\":5,\"budget_duration\":\"30d\",\"key_alias\":\"providers-test\"}" \
  | json 'd["key"]')"
case "$KEY" in sk-*) ;; *) fail "key generation returned '$KEY'" ;; esac
say "keys: virtual key covering $(echo "$MODELS" | wc -w | tr -d ' ') models"

for model in $MODELS; do
  CHAT="$(curl -sS -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word: pong\"}]}")"
  CONTENT="$(printf '%s' "$CHAT" | json 'd["choices"][0]["message"]["content"]' 2>/dev/null || true)"
  [ -n "$CONTENT" ] || fail "$model failed: $CHAT"
  say "provider: $model -> $CONTENT"
done

if [ "$STUB" = "1" ]; then
  # The stub fails gpt-6.2-astra (the upstream name: LiteLLM strips the openai/
  # prefix); config.providers.yaml falls back to GreenNode MaaS.
  FALLBACK="$(curl -sS -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d '{"model":"openai/gpt-6.2-astra","messages":[{"role":"user","content":"ping"}]}')"
  USED="$(printf '%s' "$FALLBACK" | json 'd["model"]')"
  [ "$USED" = "qwen/qwen3.8-max" ] \
    || fail "cross-provider fallback did not engage (served by: $USED)"
  say "routing: openai/gpt-6.2-astra down -> $USED"

  # And MaaS itself falls back to the self-hosted GPU model.
  SELFHOST="$(curl -sS -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    -d '{"model":"deepseek/deepseek-v4.1-flash","messages":[{"role":"user","content":"ping"}]}')"
  USED="$(printf '%s' "$SELFHOST" | json 'd["model"]')"
  case "$USED" in
    *qwen3.8-27b*) ;;
    *) fail "MaaS -> self-hosted fallback did not engage (served by: $USED)" ;;
  esac
  say "routing: MaaS deepseek-v4.1-flash down -> $USED (GPU cluster)"
fi

curl -sS -X POST "$BASE/key/delete" -H "Authorization: Bearer $MASTER_KEY" \
  -H 'Content-Type: application/json' -d "{\"keys\":[\"$KEY\"]}" >/dev/null
say "cleanup: virtual key deleted"

printf '\nall providers passed\n'
