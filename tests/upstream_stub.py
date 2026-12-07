"""Minimal OpenAI-compatible upstream, used only by CI.

It stands in for GreenNode MaaS so the gateway can be tested without an API key
or spend. One model deliberately fails so the test suite also covers the
fallback route configured in config.yaml.

Run: python upstream_stub.py   (listens on :8080)
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8080
# Comma-separated model names that answer 503, so the gateway's fallback route
# is exercised. Use the name the upstream receives: LiteLLM strips the provider
# prefix ("openai/gpt-4o" arrives here as "gpt-4o", "openai/qwen/..." as
# "qwen/..."). CI switches this per job (MaaS fallback vs cross-provider).
FAILING_MODELS = {
    m.strip()
    for m in os.environ.get("STUB_FAIL_MODELS", "qwen/qwen3.8-flash").split(",")
    if m.strip()
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep CI output readable
        sys.stderr.write("stub: " + (fmt % args) + "\n")

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        return json.loads(raw or b"{}")

    def do_GET(self):
        if self.path == "/health":
            return self._send(200, {"status": "ok"})
        return self._send(404, {"error": {"message": "not found"}})

    def do_POST(self):
        try:
            req = self._body()
        except json.JSONDecodeError:
            return self._send(400, {"error": {"message": "invalid json"}})

        model = req.get("model", "")

        if model in FAILING_MODELS:
            return self._send(
                503,
                {"error": {"message": "upstream unavailable (stub)", "type": "server_error"}},
            )

        # Anthropic Messages API shape, used by the anthropic/ provider.
        if self.path.endswith("/messages"):
            return self._send(
                200,
                {
                    "id": "msg_stub",
                    "type": "message",
                    "role": "assistant",
                    "model": model,
                    "content": [{"type": "text", "text": "pong"}],
                    "stop_reason": "end_turn",
                    "stop_sequence": None,
                    "usage": {"input_tokens": 7, "output_tokens": 1},
                },
            )

        # Google Gemini shape, used by the gemini/ provider.
        if ":generateContent" in self.path:
            return self._send(
                200,
                {
                    "candidates": [
                        {
                            "content": {"parts": [{"text": "pong"}], "role": "model"},
                            "finishReason": "STOP",
                            "index": 0,
                        }
                    ],
                    "usageMetadata": {
                        "promptTokenCount": 7,
                        "candidatesTokenCount": 1,
                        "totalTokenCount": 8,
                    },
                },
            )

        if self.path.endswith("/chat/completions"):
            return self._send(
                200,
                {
                    "id": "chatcmpl-stub",
                    "object": "chat.completion",
                    "created": 0,
                    "model": model,
                    "choices": [
                        {
                            "index": 0,
                            "message": {"role": "assistant", "content": "pong"},
                            "finish_reason": "stop",
                        }
                    ],
                    "usage": {
                        "prompt_tokens": 7,
                        "completion_tokens": 1,
                        "total_tokens": 8,
                    },
                },
            )

        if self.path.endswith("/embeddings"):
            inputs = req.get("input")
            if isinstance(inputs, str):
                inputs = [inputs]
            data = [
                {
                    "object": "embedding",
                    "index": i,
                    "embedding": [round(0.01 * (i + 1), 4)] * 8,
                }
                for i in range(len(inputs or []))
            ]
            return self._send(
                200,
                {
                    "object": "list",
                    "data": data,
                    "model": model,
                    "usage": {"prompt_tokens": 2, "total_tokens": 2},
                },
            )

        return self._send(404, {"error": {"message": "not found"}})


if __name__ == "__main__":
    print(f"stub: listening on :{PORT} (failing models: {sorted(FAILING_MODELS)})", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
