# LiteLLM gateway on a GreenNode vServer

[![CI](https://github.com/greennode-samples/sample-vserver-litellm-gateway/actions/workflows/ci.yml/badge.svg)](https://github.com/greennode-samples/sample-vserver-litellm-gateway/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[LiteLLM](https://github.com/BerriAI/litellm) is an OpenAI-compatible gateway. This sample runs it on **one
GreenNode vServer**, in front of **GreenNode MaaS**, so every application, agent, CLI or IDE plugin in your team
talks to a single endpoint — with **virtual keys**, **per-key budgets**, **routing and fallbacks** — while the real
GreenNode API key stays on the server. The same gateway can also front **OpenAI, Anthropic, Google Gemini,
OpenRouter, DeepSeek and Groq**, or models **you host on a GPU cluster** (vLLM, TGI, Ollama) — one key system and
one spend ledger for every model your team uses.

One vServer, two containers (plus Postgres and an optional TLS proxy). No Kubernetes required.

> This is the same **self-service gateway** pattern as AWS's
> [Building a self-service LLM gateway with Amazon Bedrock and LiteLLM](https://aws.amazon.com/blogs/machine-learning/building-a-self-service-llm-gateway-with-amazon-bedrock-and-litellm/):
> each team gets a key, a budget and a model catalog, and never sees the provider credential. Here the provider is
> **GreenNode MaaS** and the host is a **GreenNode vServer**.

## What you get

- **One endpoint** for every model: `https://llm.example.com/v1` speaks OpenAI Chat Completions and Embeddings.
  Point the OpenAI SDK, LangChain, an agent or a coding CLI at it and change nothing else.
- **MaaS first, other providers optional**: `config.yaml` is GreenNode-only; `config.providers.yaml` adds OpenAI,
  Anthropic, Google Gemini, OpenRouter, DeepSeek and Groq, plus a **self-hosted GPU model** next to it, with MaaS
  as the cross-provider fallback and the self-hosted model as the last line of defence.
- **Virtual keys** per application or team, each with its own model allow-list, `max_budget`, `budget_duration`,
  `rpm_limit` / `tpm_limit`. Revoke one without touching the others.
- **Model routing**: clients ask for a GreenNode model ID (`qwen/qwen3.8-flash`, `deepseek/deepseek-v4.1-flash`,
  …); the gateway retries and **falls back** to another model of the same class when one is unavailable.
- **Spend and token logs** in Postgres, visible per key in the Admin UI and through `/key/info`.
- **TLS** with an automatic Let's Encrypt certificate when you give Caddy a DNS name.
- **No secrets in your apps**: the GreenNode API key exists only in the server's `.env`.

## Architecture

![Architecture: clients call Caddy over HTTPS, Caddy proxies to the LiteLLM gateway on 127.0.0.1:4000, the gateway stores keys and spend in Postgres and routes to GreenNode MaaS, a self-hosted vLLM on a GPU cluster, or the optional commercial providers](docs/architecture.svg)

LiteLLM listens on `127.0.0.1:4000` on the host. Only Caddy is published (80/443), so the gateway is never
reachable directly from the Internet. The diagram follows the reader's `prefers-color-scheme` (light and dark).
Source: [`docs/architecture.json`](docs/architecture.json), rendered with Archify.

## Quick start (local, 2 minutes)

Prerequisites: Docker with Compose v2, `openssl`.

```bash
git clone https://github.com/greennode-samples/sample-vserver-litellm-gateway && cd sample-vserver-litellm-gateway
cp example.env .env

# 1. GreenNode API key: AI Platform → API keys → create (https://aiplatform.console.greennode.ai)
#    then paste it into GREENNODE_API_KEY in .env

# 2. Generate the two LiteLLM secrets and a Postgres password
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_MASTER_KEY
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_SALT_KEY
printf 'ci%s\n'   "$(openssl rand -hex 12)"  # -> POSTGRES_PASSWORD (letters and digits only)

docker compose up -d --wait
```

Open the Admin UI at **http://127.0.0.1:4000/ui** (username `admin`, password = `LITELLM_MASTER_KEY`), create a
virtual key, then call the gateway:

```bash
export LITELLM_API_KEY=sk-...   # the virtual key you just created
./examples/curl.sh
```

No GreenNode key at hand? Run the whole stack against a local stub instead — that is exactly what CI does:

```bash
cp example.env .env
sed -i "s|^GREENNODE_API_KEY=.*|GREENNODE_API_KEY=sk-stub|" .env
sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=stubpassword|" .env
docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d --wait
TEST_STUB=1 ./test.sh
```

## Deploy on a GreenNode vServer

The runbook below follows the GreenNode vServer documentation:
[create an instance](https://docs.greennode.ai/vserver/compute/instance/create-an-instance-by-using-the-wizard) ·
[connect by SSH](https://docs.greennode.ai/vserver/compute/instance/connect-to-virtual-server/1.-ssh-login-to-server-linux-hcm-03) ·
[security groups](https://docs.greennode.ai/vserver/compute/security/security-groups) ·
[floating IP](https://docs.greennode.ai/vserver/compute/vpc/floating-ip).

### 1. Create the vServer

In the console ([hcm-3.console.greennode.ai → vServer](https://hcm-3.console.greennode.ai/vserver/v-server/cloud-server)):

| Setting | Value for this sample |
|---|---|
| Image | Ubuntu 24.04 |
| Flavor | 2 vCPU / 4 GB is comfortable — the gateway itself measured ~1 GB RSS, plus Postgres and the OS; 2 GB is the floor |
| Network | a VPC **with a Floating IP** (the gateway needs outbound HTTPS to MaaS, and inbound 80/443 if public) |
| SSH key | your public key (or use the password sent by email) |
| Disk | 20 GB is plenty (Postgres keeps keys and logs, not prompts) |

### 2. Security group

The default security group allows **SSH on port 234**, RDP on 3490, and HTTP 80 / HTTPS 443 from anywhere.
Before you go further:

- restrict **234** to your own IP (`x.x.x.x/32`) — that is the SSH port, not 22;
- keep **80** and **443** only if you expose the gateway publicly (Caddy);
- **never open 4000**. The compose file binds it to `127.0.0.1` anyway.

Need the gateway only inside the VPC? Skip 80/443 and use an SSH tunnel from your laptop:

```bash
ssh -p 234 -L 4000:127.0.0.1:4000 stackops@<floating-ip>
# then http://127.0.0.1:4000 on your machine
```

### 3. Install Docker

```bash
ssh -p 234 stackops@<floating-ip>      # username and credentials are in the email from GreenNode
sudo apt-get update
sudo apt-get install -y docker.io docker-compose-v2 git
sudo usermod -aG docker "$USER" && newgrp docker
docker compose version
```

### 4. Deploy

```bash
git clone https://github.com/greennode-samples/sample-vserver-litellm-gateway && cd sample-vserver-litellm-gateway
cp example.env .env
nano .env        # GREENNODE_API_KEY, LITELLM_MASTER_KEY, LITELLM_SALT_KEY, POSTGRES_PASSWORD
chmod 600 .env
docker compose up -d --wait
curl -s http://127.0.0.1:4000/health/liveliness && echo
```

### 5. HTTPS (optional but recommended)

Point a DNS `A` record at the floating IP, then:

```bash
DOMAIN=llm.example.com docker compose --profile tls up -d --wait
curl -s https://llm.example.com/health/liveliness && echo
```

Caddy obtains and renews the certificate. Ports 80 and 443 must be open in the security group.

### 6. Verify from your laptop

```bash
export LITELLM_BASE_URL=https://llm.example.com
export LITELLM_API_KEY=sk-...            # a virtual key created in the Admin UI
python examples/openai_sdk.py
```

## Virtual keys and budgets

Admin UI → **Virtual Keys**, or the management API:

```bash
curl -sS -X POST "$LITELLM_BASE_URL/key/generate" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "key_alias": "team-search",
    "models": ["qwen/qwen3.8-flash", "baai/bge-m3"],
    "max_budget": 20,
    "budget_duration": "30d",
    "rpm_limit": 120
  }'
```

The response contains `key` (`sk-...`) — hand that to the application, never the master key.

> **Budgets in money need prices.** LiteLLM computes spend from per-model prices. GreenNode publishes prices on the
> [AI Platform portal](https://aiplatform.console.greennode.ai/models), not in LiteLLM's price map, so a model
> without `input_cost_per_token` / `output_cost_per_token` in `config.yaml` costs `0` in LiteLLM's books and
> `max_budget` never triggers. Either fill those two fields per model (credits per token, `1 credit = 1 VND`), or
> use `rpm_limit` / `tpm_limit`, which work without prices. Token usage is recorded either way.

## Routing and fallbacks

`config.yaml` maps each GreenNode model ID to the MaaS endpoint. Clients keep asking for the same ID:

```yaml
router_settings:
  num_retries: 2
  fallbacks:
    - qwen/qwen3.8-flash: ["deepseek/deepseek-v4.1-flash"]
    - qwen/qwen3.8-max: ["z-ai/glm-5.3"]
```

When the primary model returns a retryable error (429, 5xx, timeout), the request is retried and then served by the
fallback — the client sees a normal completion. Remove the block if you prefer hard failures, and add your own
pairs (`kimi/kimi-k2.7-code` for code, embeddings cannot fall back to a chat model).

Add a model by copying a block in `model_list`; the model must also be **enabled for your GreenNode key** in the AI
Platform console, otherwise MaaS answers 403.

## Route to other LLM providers

`config.yaml` (the default) only contains GreenNode MaaS models. `config.providers.yaml` adds the other providers
next to it. Clients still use one endpoint and one key; only the model name says where the request goes.

| Provider | Model names in the gateway | Key in `.env` |
|---|---|---|
| **GreenNode MaaS** | `qwen/qwen3.8-flash`, `qwen/qwen3.8-max`, `deepseek/deepseek-v4.1-flash`, `baai/bge-m3` | `GREENNODE_API_KEY` |
| **Self-hosted GPU** | `selfhosted/qwen3.8-27b` (vLLM / TGI / Ollama) | `SELF_HOSTED_BASE_URL` |
| OpenAI | `openai/gpt-6.2-sol` (default), `openai/gpt-6.2-astra` (premium) | `OPENAI_API_KEY` |
| Anthropic | `anthropic/claude-sonnet-5-5`, `anthropic/claude-opus-5-5`, `anthropic/claude-haiku-5-5` | `ANTHROPIC_API_KEY` |
| Google Gemini | `gemini/gemini-4-neon`, `gemini/gemini-4-hydrogen` | `GEMINI_API_KEY` |
| OpenRouter | `openrouter/openai/gpt-6.2-sol` | `OPENROUTER_API_KEY` |
| DeepSeek (direct) | `deepseek/deepseek-chat` | `DEEPSEEK_API_KEY` |
| Groq | `groq/openai/gpt-oss-120b` | `GROQ_API_KEY` |

Enable it:

```bash
# .env
LITELLM_CONFIG=config.providers.yaml
OPENAI_API_KEY=sk-...
# ... only the keys you actually have
docker compose up -d --wait
```

A provider with an empty key does not break the gateway — only calls to its models fail. Every provider can be
pointed at a proxy or an Azure/Gateway URL through its `*_API_BASE` variable.

The interesting part is **cross-provider failover**: MaaS is the safety net for the commercial providers, and
MaaS itself falls back to another MaaS model.

```yaml
router_settings:
  fallbacks:
    - openai/gpt-6.2-sol: ["qwen/qwen3.8-flash"]
    - openai/gpt-6.2-astra: ["qwen/qwen3.8-max"]
    - anthropic/claude-sonnet-5-5: ["qwen/qwen3.8-max"]
    - gemini/gemini-4-neon: ["qwen/qwen3.8-max"]
    - qwen/qwen3.8-flash: ["deepseek/deepseek-v4.1-flash"]
    - deepseek/deepseek-v4.1-flash: ["selfhosted/qwen3.8-27b"]
```

So a request for `openai/gpt-6.2-sol` keeps working (served by GreenNode) when OpenAI is rate-limited or down, and
the client only sees a normal completion.

**Model names drift.** Replace them with the ones your account exposes. To add another provider, copy a block and
use LiteLLM's provider prefix ([supported providers](https://docs.litellm.ai/docs/providers)) — `azure/...`,
`bedrock/...`, `vertex_ai/...` work the same way, with their own environment variables.

## Self-hosted models on a GPU cluster

MaaS is managed and multi-vendor. When a model has to stay inside your network — or you already run vLLM on a
**GPU vServer** or a **VKS GPU node** — point the same gateway at it. Any OpenAI-compatible server works: vLLM,
Text Generation Inference, Ollama, LM Studio.

```bash
# on the GPU node
python -m vllm.entrypoints.openai.api_server \
  --model Qwen/Qwen3.8-27B --served-model-name qwen3.8-27b --port 8000
```

```bash
# .env on the gateway vServer
SELF_HOSTED_BASE_URL=http://10.1.3.10:8000/v1   # private IP of the GPU node
SELF_HOSTED_API_KEY=none                        # or the value of vLLM --api-key
```

`config.providers.yaml` already maps `selfhosted/qwen3.8-27b` to that endpoint. Clients call it exactly like a
MaaS model, and MaaS itself falls back to it when the managed model is unavailable:

```yaml
fallbacks:
  - deepseek/deepseek-v4.1-flash: ["selfhosted/qwen3.8-27b"]
```

| Situation | `SELF_HOSTED_BASE_URL` |
|---|---|
| vLLM on the same vServer as the gateway | `http://host.docker.internal:8000/v1` (compose adds `host-gateway`) |
| GPU cluster elsewhere in the VPC | `http://<private-ip>:8000/v1` |
| Different served name | update `model` / `model_name` in the config block |

Traffic stays on the private network: no provider key, no prompt leaving your VPC. Two caveats: LiteLLM has no
price for a model it does not know, so **money budgets do not account for self-hosted tokens** (use `rpm_limit` /
`tpm_limit`, or add `input_cost_per_token`); and the GPU node is yours to size — the gateway only proxies.

## Operations

| Task | Command |
|---|---|
| Logs | `docker compose logs -f litellm` |
| Health | `curl -s localhost:4000/health/liveliness` (liveness) · `/health/readiness` |
| Upgrade | edit the image tag, then `docker compose pull && docker compose up -d --wait` |
| Backup keys/spend | `docker compose exec db pg_dump -U litellm litellm > backup-$(date +%F).sql` |
| Restore | `cat backup.sql \| docker compose exec -T db psql -U litellm -d litellm` |
| Restart after config change | `docker compose restart litellm` |
| Disk usage | `docker system df` (images are the bulk) |

Start with a 2 vCPU / 4 GB vServer. The gateway is network-bound, not CPU-bound; when one vServer is not enough,
run the same compose file on a second vServer behind a GreenNode load balancer and share the Postgres database.

## Security

- The GreenNode API key lives only in `.env` (`chmod 600`); applications only ever see virtual keys.
- `LITELLM_MASTER_KEY` is the admin credential (Admin UI password + management API). Treat it like root.
- `LITELLM_SALT_KEY` encrypts provider keys in Postgres. **Never rotate it** on a database that already holds keys.
- Port 4000 is bound to `127.0.0.1`; publish only Caddy (80/443). Restrict SSH 234 to your IP.
- The container runs read-only, without Linux capabilities, with `no-new-privileges`.
- Pin the image tag (`main-stable` → `vX.Y.Z`) before running this in production, and update on a schedule.
- Revoke a leaked virtual key with `POST /key/delete` (or the Admin UI); it does not affect other keys.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `401 unknown api key` | wrong or revoked virtual key | create a new key; check `Authorization: Bearer sk-...` |
| `403 request_denied` from MaaS | model not enabled for your GreenNode key | AI Platform → Models → enable it |
| `404 model_not_found` | model missing from `config.yaml` | add the block, `docker compose restart litellm` |
| `400 Budget has been exceeded` | key budget reached | raise `max_budget` or create a new key |
| Request hangs, then 504 | long generation, proxy timeout | models use `timeout: 600`; Caddy uses `read_timeout 600s` |
| LiteLLM restarts on boot | Postgres not ready or bad `DATABASE_URL` | `docker compose logs db litellm`; password must be URL-safe |
| `No connected db` | `DATABASE_URL` unset | keep the compose environment block intact |

## Tests

`test.sh` exercises the running stack: health, unauthenticated rejection (401), virtual key creation with a budget,
a chat completion, the fallback route, embeddings, the model catalog and `/key/info`. `test-providers.sh` does the
same for every provider in `config.providers.yaml` and checks that a failed OpenAI call (`gpt-6.2-astra`) is served by MaaS.

CI runs both against `tests/upstream_stub.py`, a tiny OpenAI/Anthropic-compatible server that fails one model on
purpose so the fallback is covered without credentials or spend.

```bash
cp example.env .env
sed -i "s|^GREENNODE_API_KEY=.*|GREENNODE_API_KEY=sk-stub|" .env
sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=stubpassword|" .env
docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d --wait
TEST_STUB=1 ./test.sh
docker compose -f docker-compose.yml -f docker-compose.ci.yml down -v
```

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Postgres, LiteLLM (127.0.0.1:4000), Caddy under the `tls` profile |
| `config.yaml` | GreenNode-only model list, fallbacks, database and master key wiring |
| `config.providers.yaml` | MaaS + OpenAI, Anthropic, OpenRouter, DeepSeek, Groq, with cross-provider fallbacks |
| `Caddyfile` | TLS termination and reverse proxy |
| `example.env` | every variable, with how to generate the secrets |
| `test.sh` | end-to-end smoke test of the running gateway |
| `test-providers.sh` | every provider in `config.providers.yaml` + cross-provider fallback |
| `tests/upstream_stub.py` | credential-free upstream used by CI |
| `examples/` | OpenAI SDK and curl clients |
| `docs/architecture.svg` | dual-theme architecture diagram shown above (source: `docs/architecture.json`) |

## Tested on

Verified on a **GreenNode vServer** (Ubuntu 22.04, 4 vCPU / 8 GB, Docker 29.10.1 + Compose v5.8.1): the full
smoke test passed (health, 401, virtual key, chat, fallback, embeddings, catalog, spend), the Admin UI answered on
`/ui`, the `tls` profile served HTTPS through Caddy, and the MaaS endpoint answered 401 without a key — so the VM
reaches `maas-llm-aiplatform-hcm.api.vngcloud.vn`. GitHub Actions runs the same suite against the stub upstream on
every push; CI never calls the paid MaaS API, so bring your own GreenNode key for the real end-to-end call.

All samples are released under the [MIT License](LICENSE).
