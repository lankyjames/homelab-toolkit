# Local AI stack: setup runbook

A self-hosted, GPU-accelerated LLM stack for a single Ubuntu host with an
NVIDIA GPU:

| Service    | Purpose                                   | Default URL on the host   |
|------------|-------------------------------------------|---------------------------|
| Ollama     | Runs local models on the GPU              | http://127.0.0.1:11434    |
| Open WebUI | Chat interface for Ollama                 | http://127.0.0.1:3000     |
| SearXNG    | Private metasearch with a JSON API        | http://127.0.0.1:8888     |
| Crawl4AI   | Fetches and extracts web pages for tools  | http://127.0.0.1:11235    |

Inside the `local-ai` Docker network the services reach each other by name,
for example `http://ollama:11434` and `http://searxng:8080`.

**Testing status:** Statically validated. `compose.yaml` passes yamllint and
was reviewed by hand; no compose engine was available offline to render it,
and the stack was not started as part of this repository's tests.

## 1. Prerequisites

- Ubuntu 22.04 or 24.04 with a recent NVIDIA driver (`nvidia-smi` works).
- Enough disk for models (several GB per model) in `DATA_DIR`.

## 2. Install Docker Engine and the Compose plugin

Follow Docker's official instructions for Ubuntu
(https://docs.docker.com/engine/install/ubuntu/). In short:

> **Review before running.** The first command removes packages that
> conflict with Docker CE (`docker.io`, `podman-docker`, `containerd`,
> `runc`, ...). Check the list against what the host uses; other containers
> or tools may depend on them. After downloading Docker's signing key,
> compare its fingerprint (`gpg --show-keys /etc/apt/keyrings/docker.asc`)
> with the fingerprint published in Docker's installation documentation.

```bash
# Remove distribution packages that conflict with Docker CE
sudo apt-get remove -y docker.io docker-compose docker-compose-v2 podman-docker containerd runc || true

sudo apt-get update
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
  sudo tee /etc/apt/sources.list.d/docker.list >/dev/null

sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
```

## 3. Install the NVIDIA Container Toolkit

Follow NVIDIA's installation guide for the container toolkit (apt
instructions), and check the repository key fingerprint against that guide. Use the current generic `stable/deb` repository; older guides
that build the URL from `$ID$VERSION_ID` point at per-release lists that no
longer exist for recent Ubuntu versions. Then register the runtime with Docker
and test GPU access from a container:

```bash
sudo apt-get install -y nvidia-container-toolkit
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker

docker info | grep -i runtimes          # should list nvidia
docker run --rm --gpus all ubuntu:24.04 nvidia-smi
```

## 4. Configure the stack

```bash
cd stacks/local-ai
cp .env.example .env
# Generate secrets and paste them into .env
openssl rand -hex 32   # WEBUI_SECRET_KEY
openssl rand -hex 32   # SEARXNG_SECRET
"${EDITOR:-nano}" .env
```

Both secrets are empty in `.env.example` on purpose: `docker compose` stops
with an error until they are set.

Review the image tags in `.env` and pin them to versions you have tested.
Keep `BIND_ADDRESS=127.0.0.1` unless the host is protected by a firewall or
the services sit behind an authenticating reverse proxy (for example the
Caddy pattern in `../vaultwarden-caddy`).

## 5. Enable the SearXNG JSON API

SearXNG only answers `format=json` requests when JSON is an enabled output
format. Start the stack once so SearXNG writes its default configuration:

```bash
docker compose up -d searxng
docker compose logs searxng | tail -n 20
```

Edit the generated file on the **host**, `${DATA_DIR}/searxng/config/settings.yml`
(mounted at `/etc/searxng/settings.yml` in the container). Make sure the
`search:` section contains:

```yaml
search:
  formats:
    - html
    - json
```

If you write the file from scratch instead, start it with
`use_default_settings: true` so everything else keeps its defaults. The secret
comes from `SEARXNG_SECRET` in `.env`, so do not leave a placeholder
`server.secret_key` in the file. Then restart and test:

```bash
docker compose restart searxng
curl -s 'http://127.0.0.1:8888/search?q=test&format=json' | head -c 300; echo
```

A `403 Forbidden` means JSON is still disabled.

## 6. Start everything and pull a model

```bash
docker compose up -d
docker compose ps
docker compose exec ollama ollama pull llama3.1:8b
docker compose exec ollama ollama list
```

Open http://127.0.0.1:3000 and create the first account. The first account
becomes the Open WebUI administrator.

## 7. Connect web search

- **Built-in web search (Open WebUI):** Admin Panel, Settings, Web Search:
  choose SearXNG and set the query URL to
  `http://searxng:8080/search?q=<query>`.
- **Crawl4AI:** tools and pipelines inside the network can call
  `http://crawl4ai:11235`. Third-party Open WebUI tools that combine search
  and crawling are not part of this repository; review their code and
  licence before installing them, and point their settings at the service
  names above.

## 8. Operations

```bash
docker compose pull && docker compose up -d   # after changing tags in .env
docker compose logs -f open-webui             # follow logs
docker compose down                           # stop (data stays in DATA_DIR)
```

Back up `DATA_DIR` (models can be re-downloaded; the Open WebUI database
under `open-webui/` holds users, chats and settings).

## Troubleshooting

| Symptom | Check |
|---|---|
| Ollama runs on the CPU | `docker compose logs ollama` for CUDA errors; repeat the `nvidia-smi` container test from step 3 |
| Open WebUI shows no models | `docker compose exec open-webui curl -s http://ollama:11434/api/tags` |
| SearXNG returns 403 for JSON | `formats` in `settings.yml` (step 5) |
| A tool cannot reach a service | It must run inside the `local-ai` network and use service names, not `localhost` |

## Security notes

- Ollama, SearXNG and Crawl4AI have no authentication. Do not publish their
  ports beyond the host without a firewall or an authenticating proxy.
- Crawl4AI fetches arbitrary URLs on request; exposing it lets anyone use the
  host as a fetch proxy.
- `.env` contains secrets; it is ignored by this repository's `.gitignore`.
