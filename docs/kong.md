# Kong AI Gateway & Per-Workspace Credentials

Lanyard supports routing Claude models through **Kong AI Gateway** (`kong/bedrock/claude-{haiku,sonnet,opus}-5-5`) at either the **install level**, the **workspace level** (personal or shared), or both.

Because every signed-in person in Lanyard automatically gets a personal workspace (and teams can create shared workspaces), storing Kong credentials on `Workspace` lets each user bring their own Kong Base URL and Virtual Key while keeping shared team workspaces isolated.

## Credential Resolution Modes

| Mode | Agent Env Vars | Behavior |
| :--- | :--- | :--- |
| **Per-workspace + install fallback (recommended)** | `KONG_VIRTUAL_KEY`, `KONG_BASE_URL` | Workspaces with their own Kong credentials use them; all other workspaces fall back to the install's gateway and key. |
| **Per-workspace only** | `KONG_WORKSPACE_CREDENTIALS=true` (leave `KONG_VIRTUAL_KEY` blank) | Kong models are offered in the catalog, and each workspace must configure its own Kong Base URL and Virtual Key in Workspace Settings before running turns. |
| **Install-wide only** | `KONG_VIRTUAL_KEY`, `KONG_BASE_URL` | Works out of the box without configuring any workspace overrides. |

## Installation (Docker Compose / Portainer)

### 1. Build the Images

```bash
docker build -t lanyard:latest .

# Optional: only needed if enabling real-time Slack Socket Mode
docker build -t lanyard-slack-sidecar:latest ./slack-sidecar
```

### 2. Configure Environment Variables

Copy `docker-compose.kong.example.yml` to `docker-compose.yml` (or paste into Portainer) and generate the required secrets:

```bash
openssl rand -hex 64   # SECRET_KEY_BASE
openssl rand -hex 32   # PI_DURABLE__SIDECAR_TOKEN
openssl rand -hex 32   # PI_DURABLE__RAILS_TOKEN (must differ from SIDECAR_TOKEN)
openssl rand -hex 32   # LANYARD_HOOK_SECRET (only if using slack-listener)
```

For Active Record encryption keys (used to encrypt per-workspace `kong_virtual_key` values at rest):

```bash
docker run --rm --entrypoint "" lanyard:latest bin/rails db:encryption:init
```

### 3. Start the Stack and Migrate

```bash
docker compose -f docker-compose.kong.example.yml up -d
# Or include Slack Socket Mode:
# docker compose -f docker-compose.kong.example.yml --profile slack up -d

docker compose -f docker-compose.kong.example.yml exec web bin/rails db:migrate
```

Verify health:

```bash
curl -i -H "Host: localhost:3000" http://127.0.0.1:3000/up
```

## Configuring Per-User / Per-Workspace Kong Credentials

1. Sign in to Lanyard and open **Workspaces** -> select your personal workspace (or a shared workspace you own).
2. Scroll to **Kong AI Gateway**.
3. Enter your **Kong Base URL** (for example, `https://gateway.example.com/bedrock`) and **Kong Virtual Key**.
4. Click **Save Kong credentials**.

Once saved:
- Every `kong/*` agent in that workspace immediately routes through that workspace's Kong Base URL and Virtual Key on the next turn (no restart required).
- The virtual key is write-only; only the last four characters are displayed as a hint.
- Editing the URL without entering a new key keeps the existing saved key.
- Clicking **Remove Kong credentials** clears both fields and reverts to the install fallback (if configured).

## Model Catalog (`config/pi_durable.yml`)

Kong routes are listed under `shared.models` in `config/pi_durable.yml`:

```yaml
- kong/bedrock/claude-sonnet-5-5
- kong/bedrock/claude-opus-5-5
- kong/bedrock/claude-haiku-5-5
```

To make a Kong model the default for new agents, update `default_model` in `config/pi_durable.yml`.

## Security & Tenancy Guarantees

- **Encryption at rest:** `Workspace#kong_virtual_key` uses Rails Active Record Encryption and is filtered from Rails logs (`:_key`).
- **No key mixing:** A workspace must provide both `kong_base_url` and `kong_virtual_key` together so a custom URL can never receive the install's shared key.
- **SSRF protection:** Workspace `kong_base_url` values must use `https://` and non-private hosts (plain `http://` is permitted only when matching the operator's `KONG_BASE_URL` host or `CONNECTORS__INTERNAL_HOSTS`).
- **Scoped sidecar lookup:** `POST /agent/kong_credentials` inherits `Sidecar::PrivateController` (`RAILS_TOKEN` bearer auth, rejects external/proxied requests, and resolves the workspace strictly through `Agent::Access.resolve(actorId, workspaceId)`).
- **Fail closed:** If the sidecar cannot reach Rails to resolve workspace credentials, the request fails rather than silently falling back to the install's key.
