# LiteLLM Gateway on a GreenNode vServer — one endpoint, many model sources

[![CI](https://github.com/greennode-samples/sample-vserver-litellm-gateway/actions/workflows/ci.yml/badge.svg)](https://github.com/greennode-samples/sample-vserver-litellm-gateway/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

> An **end-to-end, production-style** sample on **GreenNode**: [LiteLLM](https://github.com/BerriAI/litellm) runs on
> **one vServer**, in front of **GreenNode MaaS**, **models you host on a GPU cluster** (vLLM / TGI / Ollama) and the
> optional commercial providers (OpenAI, Anthropic, Google Gemini, OpenRouter, DeepSeek, Groq). Applications get a
> **virtual key** and an OpenAI-compatible base URL; the provider keys never leave the server, and every call is
> attributed, budgeted and logged in **GreenNode vDB** (managed PostgreSQL).

## Table of contents

- [The experience](#the-experience)
- [Architecture](#architecture)
- [What runs where](#what-runs-where)
- [Components](#components)
- [Layout](#layout)
- [Deployment steps](#deployment-steps)
- [Security checklist](#security-checklist)
- [Troubleshooting](#troubleshooting)
- [Verify with GreenNode](#verify-with-greennode)
- [Local development](#local-development)
- [Env reference](#env-reference)
- [API contract](#api-contract)
- [Routing and fallbacks](#routing-and-fallbacks)
- [Add GreenNode MaaS](#add-greennode-maas)
- [Other providers](#route-to-other-llm-providers)
- [Self-hosted models on a GPU cluster](#self-hosted-models-on-a-gpu-cluster)
- [Verified end-to-end](#verified-end-to-end)
- [Production hardening](#production-hardening)
- [Tests](#tests)
- [Cost and teardown](#cost-and-teardown)

---

## The experience

| Situation | What happens |
|---|---|
| A team needs an LLM | The admin creates a **virtual key** with a model allow-list, `max_budget` and `rpm_limit`; the team only receives `https://llm.example.com/v1` and `sk-...` |
| The app calls `openai/gpt-6.2-sol` while OpenAI is rate-limited | LiteLLM retries, then serves the same request from **GreenNode MaaS**; the client sees a normal `200` |
| A MaaS model is unavailable | The request falls back to the **self-hosted model on the GPU cluster** |
| A key is over budget or over its rate limit | `400 Budget has been exceeded` / `429` — other keys are unaffected |
| A request arrives without a key | `401` from the gateway; nothing reaches a provider |
| The app asks for a model that is not in the config | `404 model_not_found`; the request is never forwarded |
| A model is not enabled for the GreenNode key | `403 request_denied` from MaaS, with the same message as the direct API |
| Someone opens the gateway from the Internet on `:4000` | Nothing listens there: the container binds `127.0.0.1`, only Caddy is published |
| The admin wants to know who spent what | `/key/info` and the Admin UI show tokens and spend per key, read from vDB |

## Architecture

![Architecture: clients call Caddy over HTTPS, Caddy proxies to the LiteLLM gateway on 127.0.0.1:4000, the gateway stores keys and spend in a managed PostgreSQL on GreenNode vDB and routes to GreenNode MaaS, a self-hosted vLLM on a GPU cluster, or the optional commercial providers; on-premises networks and admins reach it over VPC peering](docs/architecture.svg)

The request path is the same for every source: the client asks for a **model name**, the gateway decides where it
goes. LiteLLM listens on `127.0.0.1:4000` on the host; only Caddy is published (80/443). The diagram also shows
the optional on-premises path: VPC peering lets an on-prem admin and network reach the gateway on its private IP
(SSH 234, Admin UI) without exposing either. It is a self-contained SVG: icons are embedded, no external requests.

## What runs where

| Component | Runs on | Placement and network | Reachable from | Deploy guide |
|---|---|---|---|---|
| **Caddy** | gateway vServer, Docker | public 80/443, Floating IP, automatic Let's Encrypt certificate | the Internet (clients) | `docker compose --profile tls` ([step 7](#deployment-steps)) |
| **LiteLLM** | gateway vServer, Docker | `127.0.0.1:4000`, never published; read-only container, no capabilities | Caddy only | `docker compose` service `litellm` |
| **GreenNode vDB** (managed PostgreSQL) | managed service | private endpoint `:5432`, security group open only to the gateway | LiteLLM only | [step 4](#deployment-steps) |
| **Self-hosted model** (vLLM / TGI / Ollama) | **GPU vServer** or **VKS GPU node**, in your VPC | private IP `:8000`, no public ingress, no egress needed | the gateway only | [self-hosted section](#self-hosted-models-on-a-gpu-cluster) |
| **GreenNode MaaS** | managed | HTTPS, `maas-llm-aiplatform-hcm.api.vngcloud.vn` | the gateway | `GREENNODE_API_KEY` |
| **Commercial providers** | managed | HTTPS | the gateway | per-provider key in `.env` |

The sample is one vServer plus one Docker Compose project. There is no Kubernetes requirement; the same compose file
runs unchanged on a larger vServer.

## Components

- **LiteLLM proxy** (`ghcr.io/berriai/litellm:main-stable`): the gateway itself. It exposes an OpenAI-compatible
  `/v1`, keeps the model catalogue in `config.yaml` / `config.providers.yaml`, enforces virtual keys, budgets and
  rate limits, retries and falls back between models, and records spend. Its Admin UI (`/ui`) is the day-to-day
  console for keys and usage.
- **GreenNode vDB (PostgreSQL)**: virtual keys, budgets and spend logs, as a managed instance outside the vServer.
  Without a database LiteLLM runs stateless: keys and budgets would not exist, which defeats the purpose of the
  gateway. `docker-compose.yml` still ships a local `db` container for development and CI; production uses
  `docker-compose.vdb.yml` and `DATABASE_URL`.
- **Caddy 2**: TLS termination and reverse proxy, automatic certificate when `DOMAIN` points at the vServer's
  Floating IP. `read_timeout 600s` because GreenNode MaaS asks clients for a 10-minute timeout on long generations.
- **`config.yaml`**: GreenNode MaaS only — the smallest useful deployment (one key, sovereign models).
- **`config.providers.yaml`**: MaaS **plus** OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, Groq **plus** the
  self-hosted GPU model. Selected with `LITELLM_CONFIG`.
- **`tests/upstream_stub.py`**: an OpenAI- and Anthropic-compatible stub used by CI; it fails a configurable model
  on purpose so the fallback path is tested without credentials or spend.
- **`test.sh` / `test-providers.sh`**: end-to-end smoke tests against the running stack (health, auth, keys, chat,
  embeddings, fallbacks, spend).

## Layout

```
├── docker-compose.yml        # db · litellm (127.0.0.1:4000) · caddy (profile "tls")
├── docker-compose.ci.yml     # CI override: every provider points at the local stub
├── docker-compose.vdb.yml    # production: managed PostgreSQL on GreenNode vDB
├── config.yaml               # GreenNode MaaS only (default)
├── config.providers.yaml     # MaaS + OpenAI/Anthropic/Gemini/OpenRouter/DeepSeek/Groq + self-hosted GPU
├── Caddyfile                 # TLS + reverse proxy, 600 s read timeout
├── example.env               # every variable, with how to generate the secrets
├── test.sh                   # 9 checks on the default config
├── test-providers.sh         # 10 models + 2 failover checks on config.providers.yaml
├── tests/upstream_stub.py    # OpenAI/Anthropic/Gemini stub for CI (no credentials)
├── examples/                 # OpenAI SDK and curl clients
└── docs/                     # architecture.svg (hand-drawn, self-contained)
```

## Deployment steps

Do the steps in this order. Console: **[hcm-3.console.greennode.ai](https://hcm-3.console.greennode.ai)** for
vServer, **[aiplatform.console.greennode.ai](https://aiplatform.console.greennode.ai)** for the MaaS API key.

0. **Prerequisites.** A GreenNode account with billing active, a **MaaS API key** with the models you need
   **enabled** ([step-by-step guide](#add-greennode-maas)), and Docker/Compose on your laptop to build the `.env`
   (or `openssl` only).

1. **Create the vServer** ([wizard](https://docs.greennode.ai/vserver/compute/instance/create-an-instance-by-using-the-wizard)):

   | Setting | Value for this sample |
   |---|---|
   | Image | Ubuntu 24.04 (22.04 works; this sample was verified on 22.04) |
   | Flavor | 2 vCPU / 4 GB — the gateway measured ~1 GB RSS, plus the OS; 2 GB is the floor |
   | Network | a VPC **with a Floating IP** (inbound 80/443, outbound HTTPS to MaaS) |
   | SSH key | your public key (or the password sent by email) |
   | Disk | 20 GB is plenty (keys and spend logs live in vDB, not on the vServer) |

2. **Security group** ([docs](https://docs.greennode.ai/vserver/compute/security/security-groups)). The default
   group allows **SSH on port 234**, RDP 3490, HTTP 80 and HTTPS 443 from anywhere. Before going further:

   - restrict **234** to your own IP (`x.x.x.x/32`) — that is the SSH port, not 22;
   - **close RDP 3490** — this sample does not use it;
   - keep **80** and **443** only if the gateway is public (Caddy);
   - **never open 4000**; the compose file binds it to `127.0.0.1` anyway.

3. **Install Docker** (the sample was verified with Docker 29.10.1 and Compose v5.8.1):

   ```bash
   ssh -p 234 stackops@<floating-ip>      # username and credentials are in the email from GreenNode
   sudo apt-get update
   sudo apt-get install -y ca-certificates curl gnupg git
   sudo install -m 0755 -d /etc/apt/keyrings
   curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
   echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
     https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" \
     | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
   sudo apt-get update
   sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
   sudo usermod -aG docker "$USER" && newgrp docker
   docker compose version
   ```

4. **Create the managed PostgreSQL on vDB**
   ([docs](https://docs.greennode.ai/vdb/relational-database-service-rds/postgresql-standalone)):

   - vDB → **Create RDS Instance** → PostgreSQL. **Standalone** is enough for development; use a **Cluster** for
     production (automatic failover, Backup Center).
   - Master username: not `postgres`, `admin`, `cron_admin`, `robot_zmon`, `vngpooler`, `vngpam`, `vngrep`,
     `vngsuperrole` (reserved). Record the password.
   - Put the instance in the **same VPC** as the gateway and copy the **private endpoint** and port (`5432`).
   - **Security group rules**: allow `5432` **only from the gateway vServer**. A new instance accepts
     `0.0.0.0/0` until you change it.
   - Database name: create `litellm` (or keep the default and use it in the URL).
   - Connection string: `DATABASE_URL=postgresql://<user>:<password>@<private-endpoint>:5432/litellm`.

5. **Clone and configure.**

   ```bash
   git clone https://github.com/greennode-samples/sample-vserver-litellm-gateway
   cd sample-vserver-litellm-gateway
   cp example.env .env
   printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_MASTER_KEY
   printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_SALT_KEY
   nano .env                                    # GREENNODE_API_KEY, DATABASE_URL, the two secrets
   chmod 600 .env
   ```

6. **Start the gateway.**

   ```bash
   docker compose -f docker-compose.yml -f docker-compose.vdb.yml up -d --wait
   docker compose -f docker-compose.yml -f docker-compose.vdb.yml ps
   curl -s http://127.0.0.1:4000/health/liveliness && echo
   ```

7. **HTTPS.** Point a DNS `A` record at the Floating IP, then:

   ```bash
   DOMAIN=llm.example.com docker compose -f docker-compose.yml -f docker-compose.vdb.yml --profile tls up -d --wait
   curl -s https://llm.example.com/health/liveliness && echo
   ```

   Ports 80 and 443 must be open in the security group; Caddy obtains and renews the certificate.

8. **Create the first virtual key.** The admin surface (`/ui`, `/key/*`, `/user/*` …) is **not public** by
   default: Caddy answers **403** for it from the Internet. Two ways in:

   - **ADMIN_CIDR**: set it in `.env` to the CIDR that may use the admin surface (for example your on-premise
     range over VPC peering), then open `https://llm.example.com/ui/`;
   - **SSH tunnel** (the default, no `ADMIN_CIDR`): run
     `ssh -p 234 -L 4000:127.0.0.1:4000 stackops@<floating-ip>` and open `http://127.0.0.1:4000/ui/` on your
     laptop. Port 4000 is bound to loopback on the vServer, so the tunnel is the only way in.

   Log in with `admin` / `LITELLM_MASTER_KEY`. Create a key from the server, or through the tunnel:

   ```bash
   curl -sS -X POST http://127.0.0.1:4000/key/generate \
     -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
     -d '{"key_alias":"team-search","models":["qwen/qwen3.8-flash"],"max_budget":20,"budget_duration":"30d","rpm_limit":60}'
   ```

   `max_budget` is enforced in money only when the model has `input_cost_per_token` / `output_cost_per_token` in
   `config.yaml` (both are commented out in this sample — no real prices); without prices, use `rpm_limit` /
   `tpm_limit`. Client traffic to `/v1/*` is not affected by the admin block.

   > Docker caveat: Caddy runs in a container, so `remote_ip` is the **Docker bridge address** (for example
   > `172.18.0.1`), not your laptop's `127.0.0.1`. With the default `ADMIN_CIDR=127.0.0.1/32` nobody reaches the admin
   > surface through Caddy — use the SSH tunnel, or set `ADMIN_CIDR` to the real admin range (the bridge subnet
   > `172.16.0.0/12` only for a local test). IPv6 setups can differ again: verify with `docker compose logs caddy`.

9. **Verify end to end** from your laptop:

   ```bash
   export LITELLM_BASE_URL=https://llm.example.com LITELLM_API_KEY=sk-...
   python examples/openai_sdk.py
   ```

   Optional: add commercial providers or a self-hosted GPU model — see
   [Other providers](#route-to-other-llm-providers) and
   [Self-hosted models](#self-hosted-models-on-a-gpu-cluster).

## Security checklist

- [ ] **`.env` is `chmod 600`** and never committed; the provider keys exist only there and in LiteLLM's encrypted store.
- [ ] **`LITELLM_MASTER_KEY`** is long and random; it is the admin credential (Admin UI password + management API).
- [ ] **`LITELLM_SALT_KEY`** is backed up and **never rotated** on a database that already holds keys.
- [ ] **Port 4000 is not published**; `docker compose ps` shows `127.0.0.1:4000->4000`, and the security group has no 4000 rule.
- [ ] **SSH 234 is restricted** to your own IP; the default group otherwise allows it from anywhere.
- [ ] **TLS** is enabled (`--profile tls`), ports 80/443 only, and `https://…/health/liveliness` answers.
- [ ] **Virtual keys, not the master key**, are handed to applications; the master key stays with the admin.
- [ ] **Admin UI and /key/* are not public**: `ADMIN_CIDR` is set to your admin range, or you use an SSH tunnel.
- [ ] **Budgets** are set per key (money budgets need per-model prices, see [routing](#routing-and-fallbacks)) or `rpm_limit` / `tpm_limit`.
- [ ] **The image is pinned** to a release tag instead of `main-stable` before production, and updated on a schedule.
- [ ] **vDB security group** allows `5432` only from the gateway vServer, not `0.0.0.0/0`; backups are enabled (Cluster → Backup Center) or taken with `pg_dump`.
- [ ] **A leaked virtual key is revoked** with `POST /key/delete`; rotating it does not affect other keys.

## Troubleshooting

| Symptom | Likely cause | What to check |
|---|---|---|
| `401 unknown api key` | wrong or revoked virtual key | create a new key; `Authorization: Bearer sk-...`; the master key is not a client key |
| `403 request_denied` (from MaaS) | the model is not enabled for your GreenNode key | AI Platform → Models → enable it; the same message appears when calling MaaS directly |
| `404 model_not_found` | the model is not in the active config | add the block to `config.yaml` / `config.providers.yaml`, then `docker compose restart litellm` |
| `400 Budget has been exceeded` | key budget reached | raise `max_budget`, create a new key, or check that prices are configured |
| Spend stays `0` | LiteLLM has no price for the model (all GreenNode and self-hosted models) | add `input_cost_per_token` / `output_cost_per_token` in `model_info`, or rely on `rpm_limit` / `tpm_limit` |
| Request hangs, then `504` | long generation, proxy timeout | models use `timeout: 600`; Caddy uses `read_timeout 600s`; the client should use a 10-minute timeout |
| `502` from Caddy | LiteLLM is not healthy | `docker compose logs litellm`; `curl localhost:4000/health/liveliness` |
| LiteLLM restarts at boot | `DATABASE_URL` malformed, or the local `db` not ready | `docker compose logs litellm`; the password must be URL-safe (letters and digits) |
| `No connected db` on key creation | `DATABASE_URL` unset | with vDB, pass `-f docker-compose.vdb.yml`; with local dev, use the default compose |
| `connection refused` to vDB | security group or wrong endpoint | vDB → Connectivity & Security: private endpoint, port 5432, SG allows the gateway |
| `password authentication failed` for vDB | wrong master user/password, or reserved username | reset it in vDB → Action → Edit Database; do not use `postgres`/`admin` |
| LiteLLM hangs on startup | migrations cannot reach vDB | `docker compose logs litellm`; `psql "$DATABASE_URL" -c 'select 1'` from the gateway |
| `connection refused` to `host.docker.internal:8000` | vLLM is not listening on the GPU host | `curl http://<gpu-host>:8000/v1/models`; check `--host 0.0.0.0` and the port |
| Caddy cannot get a certificate | DNS not pointing at the Floating IP, or 80/443 closed | `docker compose logs caddy`; `dig +short llm.example.com`; security group |
| Admin UI login fails | wrong master key | the password is exactly `LITELLM_MASTER_KEY`; the username is `admin` |
| `docker compose up` refuses to start | a required variable is empty | `${VAR:?}` fails fast: `POSTGRES_PASSWORD`, `GREENNODE_API_KEY`, `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY` |
| TLS profile does not start | Caddy port already in use | `sudo ss -ltnp \| grep -E ':80\|:443'` |

## Verify with GreenNode

These points were **verified on a real vServer** for this sample, or are worth confirming with GreenNode before
production:

1. **SSH port 234, user `stackops`** — verified. The default security group allows 234 from anywhere: restrict it.
2. **Default security group ports** — 234 (SSH), 3490 (RDP), 80 and 443 from anywhere; documented and observed.
3. **Floating IP** — required for inbound traffic to a vServer in a VPC; associated from the vServer or Floating IP page.
4. **Outbound to MaaS** — verified: `GET https://maas-llm-aiplatform-hcm.api.vngcloud.vn/v1/models` answers **401**
   without a key from the vServer, so egress works.
5. **MaaS model availability** — a model must be **enabled for your key**, otherwise 403 `request_denied`; the
   catalogue and prices are on the portal, not in this repository.
6. **GPU driver on a GPU vServer** — VKS GPU nodes ship **without** the NVIDIA driver/device plugin (see
   [sample-vks-gpu-hami](https://github.com/greennode-samples/sample-vks-gpu-hami)). Confirm the driver and CUDA
   version on a GPU **vServer** before installing vLLM.
7. **Certificate issuance** — Caddy needs a public DNS name pointing at the Floating IP and ports 80/443 open;
   otherwise use the HTTP profile or an SSH tunnel.
8. **LiteLLM image tag** — `main-stable` moves; pin a tested release before production.
9. **Provider model names** — vendor catalogues change (OpenAI/Anthropic/Gemini IDs are from December 2026);
   update `config.providers.yaml` when a provider retires a model.

## Local development

Requirements: Docker with the Compose plugin, `openssl`, `python3` (for the tests' JSON parsing).

```bash
git clone https://github.com/greennode-samples/sample-vserver-litellm-gateway && cd sample-vserver-litellm-gateway
cp example.env .env
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # LITELLM_MASTER_KEY
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # LITELLM_SALT_KEY
printf 'pg%s\n'  "$(openssl rand -hex 12)"   # POSTGRES_PASSWORD
nano .env        # GREENNODE_API_KEY=sk-stub for the stub run below, or your real MaaS key
docker compose up -d --wait
# Admin UI: http://127.0.0.1:4000/ui  (admin / LITELLM_MASTER_KEY)
```

No GreenNode key at hand? Run the whole stack against the local stub — exactly what CI does:

```bash
cp example.env .env
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_MASTER_KEY
printf 'sk-%s\n' "$(openssl rand -hex 32)"   # -> LITELLM_SALT_KEY
printf 'pg%s\n'  "$(openssl rand -hex 12)"   # -> POSTGRES_PASSWORD
sed -i "s|^GREENNODE_API_KEY=.*|GREENNODE_API_KEY=sk-stub|" .env
sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=stubpassword|" .env
docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d --wait
TEST_STUB=1 ./test.sh
```

To try the multi-provider catalogue locally, set `LITELLM_CONFIG=config.providers.yaml` and run
`TEST_STUB=1 ./test-providers.sh`; every provider points at the stub, so no vendor key is needed.

## Env reference

| Variable | Required | Meaning |
|---|---|---|
| `GREENNODE_API_KEY` | Yes | MaaS API key (AI Platform → API keys); the models must be enabled for it |
| `GREENNODE_MAAS_BASE_URL` | default | `https://maas-llm-aiplatform-hcm.api.vngcloud.vn/v1`; keep the `/v1` |
| `LITELLM_MASTER_KEY` | Yes | admin key: Admin UI password + `/key/*` management API; generate with `openssl rand -hex 32` prefixed by `sk-` |
| `LITELLM_SALT_KEY` | Yes | encrypts provider keys stored in the database (vDB); **never rotate** it on a populated database |
| `DATABASE_URL` | Yes (vDB) | `postgresql://<user>:<password>@<vdb-private-endpoint>:5432/litellm`; used with `docker-compose.vdb.yml` |
| `POSTGRES_DB` · `POSTGRES_USER` · `POSTGRES_PASSWORD` | local only | the `db` container for development/CI; ignored when `DATABASE_URL` points at vDB |
| `LITELLM_CONFIG` | default `config.yaml` | switch to `config.providers.yaml` for the multi-provider catalogue |
| `DOMAIN` | optional | public hostname for the `tls` profile (Caddy + Let's Encrypt); empty = local use |
| `OPENAI_API_KEY` · `OPENAI_API_BASE` | optional | OpenAI models (`gpt-6.2-sol`, `gpt-6.2-astra`) |
| `ANTHROPIC_API_KEY` · `ANTHROPIC_API_BASE` | optional | Anthropic models (`claude-{sonnet,opus,haiku}-5-5`) |
| `GEMINI_API_KEY` · `GEMINI_API_BASE` | optional | Google Gemini (`gemini-4-neon`, `gemini-4-hydrogen`) |
| `OPENROUTER_API_KEY` · `OPENROUTER_API_BASE` | optional | OpenRouter (`openrouter/openai/gpt-6.2-sol`) |
| `DEEPSEEK_API_KEY` · `DEEPSEEK_API_BASE` | optional | DeepSeek direct (`deepseek/deepseek-chat`) |
| `GROQ_API_KEY` · `GROQ_API_BASE` | optional | Groq (`groq/openai/gpt-oss-120b`) |
| `SELF_HOSTED_BASE_URL` | optional | OpenAI-compatible server on the GPU cluster, e.g. `http://10.1.3.10:8000/v1` or `http://host.docker.internal:8000/v1` |
| `SELF_HOSTED_API_KEY` | optional | the secret passed to vLLM `--api-key`; vLLM has no authentication without it |
| `STUB_FAIL_MODELS` | CI only | comma-separated **upstream** model names the stub answers 503 for (provider prefix stripped) |

Secrets (`GREENNODE_API_KEY`, provider keys, `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `POSTGRES_PASSWORD`) live
only in `.env` on the vServer. Applications receive virtual keys, never these values.

## API contract

The gateway speaks OpenAI; the management API is LiteLLM's.

| Method | Path | Description |
|---|---|---|
| POST | `/v1/chat/completions` | chat completion, `stream: true` supported (SSE); `Authorization: Bearer sk-...` (virtual key) |
| POST | `/v1/embeddings` | embeddings (`baai/bge-m3` on MaaS, or any configured embedding model) |
| GET | `/v1/models` | models this key may use |
| GET | `/health/liveliness` · `/health/readiness` | liveness · readiness (no key) |
| GET | `/ui` | Admin UI (admin surface: `ADMIN_CIDR` or SSH tunnel; `admin` / `LITELLM_MASTER_KEY`) |
| POST | `/key/generate` | create a virtual key (master key, admin surface) — body: `models`, `max_budget`, `budget_duration`, `rpm_limit`, `key_alias` |
| GET | `/key/info?key=sk-...` | budget, spend and limits of a key (master key) |
| POST | `/key/delete` | revoke keys — body: `{"keys":["sk-..."]}` (master key) |

Long generations: set the client timeout to at least 10 minutes, or stream. Every response from MaaS carries
`x-kong-request-id`; log it.

## Routing and fallbacks

`config.yaml` maps each GreenNode model ID to the MaaS endpoint. Clients keep asking for the same ID:

```yaml
router_settings:
  num_retries: 2
  fallbacks:
    - openai/gpt-6.2-sol: ["qwen/qwen3.8-flash"]
    - openai/gpt-6.2-astra: ["qwen/qwen3.8-max"]
    - anthropic/claude-sonnet-5-5: ["qwen/qwen3.8-max"]
    - gemini/gemini-4-neon: ["qwen/qwen3.8-max"]
    - qwen/qwen3.8-flash: ["deepseek/deepseek-v4.1-flash"]
    - deepseek/deepseek-v4.1-flash: ["selfhosted/qwen3.8-27b"]
```

When the primary model returns a retryable error (429, 5xx, timeout), the request is retried and then served by the
fallback — the client sees a normal completion. Commercial providers fall back to MaaS, MaaS falls back to another
MaaS model, and the last line of defence is the self-hosted GPU model.

Add a model by copying a block in `model_list`; it must also be **enabled for your GreenNode key** in the AI
Platform console, otherwise MaaS answers 403.

## Add GreenNode MaaS

MaaS is the default upstream: LiteLLM adds virtual keys, budgets and fallbacks on top of the same API you would call
directly. Five minutes, five steps.

### 1. Account, billing and models

1. Sign in to the AI Platform: **[aiplatform.console.greennode.ai](https://aiplatform.console.greennode.ai)**.
2. Activate billing. MaaS is billed in **credits** (`1 credit = 1 VND`): prepaid accounts top up first, postpaid
   accounts are billed monthly. With a zero balance every model is disabled.
3. Open **Models** and use **Enable / disable models** to enable the models you need (individually or in bulk).

> A model that is **not enabled** for your account answers **403 `request_denied`** — the same error you would get
> calling MaaS directly. Enabling a model is per account, not per key.

### 2. Create an API key

1. In AI Platform, open **API Keys** → **Create an API key** (maximum **2** keys per account).
2. Give it a name, optionally set it as default, then **Create API key**.
3. Copy it with the **︙ → View API Key** action. Treat it like a password: it can spend your credits.

### 3. Point the gateway at MaaS

In `.env` on the gateway vServer:

```bash
GREENNODE_MAAS_BASE_URL=https://maas-llm-aiplatform-hcm.api.vngcloud.vn/v1   # keep the /v1
GREENNODE_API_KEY=<your MaaS API key>
```

The key is sent as `Authorization: Bearer <key>` (MaaS also accepts `x-api-key`, which LiteLLM uses when you call
Anthropic-style endpoints). Nothing else is needed: `config.yaml` already references both variables.

### 4. Add the model to the catalogue

Every MaaS model is addressed as `vendor/model` (see the
[model list](https://docs.greennode.ai/ai-stack/model-as-a-service/models.md)). Add one block per model in
`config.yaml` (or `config.providers.yaml`):

```yaml
- model_name: qwen/qwen3.8-flash          # the name clients ask the gateway for
  litellm_params:
    model: openai/qwen/qwen3.8-flash      # openai/ = OpenAI-compatible client, then the MaaS model ID
    api_base: os.environ/GREENNODE_MAAS_BASE_URL
    api_key: os.environ/GREENNODE_API_KEY
    timeout: 600                          # MaaS asks clients for a 10-minute timeout
  model_info:
    mode: chat                            # or: embedding
    max_input_tokens: 1000000
```

Embeddings use the same shape with `model: openai/baai/bge-m3` and `model_info.mode: embedding`.

### 5. Restart and verify

```bash
docker compose -f docker-compose.yml -f docker-compose.vdb.yml up -d --wait

# the catalogue the gateway exposes (master key)
curl -s http://127.0.0.1:4000/v1/models \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" | jq -r '.data[].id'

# a real completion through the gateway
curl -s http://127.0.0.1:4000/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"qwen/qwen3.8-flash","messages":[{"role":"user","content":"hello"}]}' | jq -r '.choices[0].message.content'
```

Or open **Admin UI → Playground**, pick the model and send a message. The same key works against
`https://maas-llm-aiplatform-hcm.api.vngcloud.vn/v1` directly, which is useful to tell a gateway problem from a
MaaS problem.

### If it does not work

| Symptom | Cause | Fix |
|---|---|---|
| `401 unknown api key` / `401 request_denied` | wrong, revoked or missing key | recreate it in **API Keys**; check for a trailing space in `.env` |
| `403 request_denied` | the model is not enabled for the account, or the balance is zero | **Models → Enable**, top up credits |
| `404 model_not_found` | the model is missing from `config.yaml`, or the ID is misspelled | add the block with the exact `vendor/model` ID, restart LiteLLM |
| `502` / timeout | long generation, proxy timeout | keep `timeout: 600` on the model and `read_timeout 600s` in the Caddyfile |
| Works directly, fails through the gateway | `GREENNODE_*` not passed to the container | `docker compose config` shows the resolved environment; restart with `up -d` |

MaaS endpoints available through the gateway: `/v1/chat/completions`, `/v1/messages` (Anthropic shape),
`/v1/responses`, `/v1/embeddings`, `/v1/rerank`, `/v1/models`. Model IDs, context windows and prices are on the
[model list](https://docs.greennode.ai/ai-stack/model-as-a-service/models.md) and in the portal.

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
  --model Qwen/Qwen3.8-27B --served-model-name qwen3.8-27b --host 0.0.0.0 --port 8000 \
  --api-key "$VLLM_API_KEY"
```

```bash
# .env on the gateway vServer
SELF_HOSTED_BASE_URL=http://10.1.3.10:8000/v1   # private IP of the GPU node
SELF_HOSTED_API_KEY=<the same secret>           # matches vLLM --api-key
```

`config.providers.yaml` already maps `selfhosted/qwen3.8-27b` to that endpoint. Clients call it exactly like a
MaaS model, and MaaS itself falls back to it when the managed model is unavailable.

| Situation | `SELF_HOSTED_BASE_URL` |
|---|---|
| vLLM on the same vServer as the gateway | `http://host.docker.internal:8000/v1` (compose adds `host-gateway`) |
| GPU cluster elsewhere in the VPC | `http://<private-ip>:8000/v1` |
| Different served name | update `model` / `model_name` in the config block |

vLLM has **no authentication** without `--api-key`; if you skip the flag, allow port 8000 only from the gateway
vServer in the security group. Traffic stays on the private network: no provider key, no prompt leaving your VPC.
Two caveats: LiteLLM has no price for a model it does not know, so **money budgets do not account for self-hosted
tokens** (use `rpm_limit` / `tpm_limit`, or add `input_cost_per_token`); and the GPU node is yours to size — the
gateway only proxies.

## Verified end-to-end

Run on a **GreenNode vServer** (Ubuntu 22.04, 4 vCPU / 8 GB, Docker 29.10.1, Compose v5.8.1), against the CI stub
so no vendor credit was spent:

```
ok   health: http://127.0.0.1:4000/health/liveliness
ok   auth: unauthenticated call -> 401
ok   keys: created a virtual key (max_budget 5, 30d)
ok   chat: qwen/qwen3.8-flash -> pong
ok   routing: fallback qwen/qwen3.8-flash -> deepseek/deepseek-v4.1-flash
ok   embeddings: baai/bge-m3 -> 2 vectors
ok   models: 6 available
ok   spend: key/info tracks the key (alias: smoke-test)
ok   cleanup: virtual key deleted
```

and the multi-provider config:

```
ok   provider: openai/gpt-6.2-sol -> pong
ok   provider: anthropic/claude-sonnet-5-5 -> pong
ok   provider: anthropic/claude-haiku-5-5 -> pong
ok   provider: gemini/gemini-4-neon -> pong
ok   provider: gemini/gemini-4-hydrogen -> pong
ok   provider: openrouter/openai/gpt-6.2-sol -> pong
ok   provider: deepseek/deepseek-chat -> pong
ok   provider: groq/openai/gpt-oss-120b -> pong
ok   provider: qwen/qwen3.8-flash -> pong
ok   provider: selfhosted/qwen3.8-27b -> pong
ok   routing: openai/gpt-6.2-astra down -> qwen/qwen3.8-max
ok   routing: MaaS deepseek-v4.1-flash down -> qwen3.8-27b (GPU cluster)
```

Also verified: the Admin UI answers on `/ui` from loopback (307 to login), the `tls` profile serves HTTPS through Caddy
(`/health/liveliness` → 200), and the vServer reaches the real MaaS endpoint (`/v1/models` → 401 without a key).

**Not verified:** a paid completion against MaaS or a commercial provider (no key was used), a real vLLM on a GPU
node (the route was exercised through the stub), and a real vDB instance (CI uses the local `db` container; the vDB
path is the same `DATABASE_URL` contract). Bring your own keys and a vDB endpoint to repeat the last mile.

## Production hardening

| Guard | How |
|---|---|
| **No public gateway port** | LiteLLM binds `127.0.0.1:4000`; only Caddy publishes 80/443. Never add a 4000 rule to the security group |
| **Least-privilege container** | `read_only`, `cap_drop: ALL`, `no-new-privileges`, `tmpfs` for the migration dir |
| **TLS** | Caddy with automatic certificate; HTTP/2 and compression enabled; 600 s read timeout for long generations |
| **Secrets** | provider and master keys only in `.env` (`chmod 600`); the salt key encrypts stored provider keys |
| **Virtual keys** | one key per app/team, model allow-list, `max_budget`, `budget_duration`, `rpm_limit` / `tpm_limit` |
| **Revocation** | `POST /key/delete` per key; rotating a client key does not affect the others |
| **Model allow-list** | a key cannot call a model outside its `models` list, even if the config contains it |
| **Resource and log limits** | for a long-running gateway set `mem_limit` / `cpus` and `logging: max-size` in the compose file (not set in this sample) |
| **Pin images** | pin `litellm`, `caddy` and `postgres` by digest before production; `main-stable` moves |
| **Backups** | enable vDB Backup Center (Cluster) or schedule `pg_dump "$DATABASE_URL"`; the local dev volume survives restarts but not `down -v` |
| **SSH** | port 234 restricted to the admin IP, key-only authentication, no password login |
| **Observability** | `docker compose logs -f litellm`, `/health/readiness`, spend per key in `/key/info` |

## Tests

```bash
docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d --wait
TEST_STUB=1 ./test.sh            # default config: 9 checks
docker compose -f docker-compose.yml -f docker-compose.ci.yml down -v
LITELLM_CONFIG=config.providers.yaml docker compose -f docker-compose.yml -f docker-compose.ci.yml up -d --wait
TEST_STUB=1 ./test-providers.sh   # 10 models + 2 failover checks
```

`test.sh` covers health, unauthenticated rejection (401), virtual key creation with a budget, a chat completion,
the MaaS fallback, embeddings, the model catalog and `/key/info`. `test-providers.sh` calls every provider and
checks two failovers: OpenAI → MaaS and MaaS → self-hosted GPU.

CI runs both jobs on every push against `tests/upstream_stub.py`, a small OpenAI/Anthropic/Gemini-compatible server
that fails a configurable model on purpose. No network, no credentials, no spend.

## Cost and teardown

- **vServer**: one instance, billed hourly — 2 vCPU / 4 GB is comfortable, 2 GB is the floor. A Floating IP is
  billed separately; the disk is the OS and Docker images.
- **vDB**: a managed PostgreSQL instance, billed by flavor/storage (Standalone for development, Cluster for
  production with failover and Backup Center). No database container or volume on the gateway vServer.
- **MaaS**: pay per token/credit from the AI Platform balance (`1 credit = 1 VND`); the gateway adds no provider
  fee. Commercial providers are billed by them directly.
- **GPU cluster**: the self-hosted model is your own GPU vServer / VKS node, billed by GreenNode for compute, not
  per token.
- **Teardown**: `docker compose down -v` deletes the containers **and the keys/spend database** (export first);
  `docker compose down` keeps the volume. Then delete the Floating IP and the vServer, revoke the MaaS key and the
  provider keys, and remove the DNS record. Use the `agentbase-teardown` skill for the AgentBase side.

All samples are released under the [MIT License](LICENSE).
