#!/usr/bin/env sh
# Minimal request through the gateway.
#
#   export LITELLM_API_KEY=sk-...    # a virtual key, not the master key
#   ./examples/curl.sh
set -eu

BASE="${LITELLM_BASE_URL:-http://127.0.0.1:4000}"
: "${LITELLM_API_KEY:?export LITELLM_API_KEY=sk-...}"

curl -sS "$BASE/v1/chat/completions" \
  -H "Authorization: Bearer $LITELLM_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "qwen/qwen3.8-flash",
    "messages": [{"role": "user", "content": "Say hello in five words."}]
  }'
