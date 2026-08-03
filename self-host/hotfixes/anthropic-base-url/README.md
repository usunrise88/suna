# Hotfix: `anthropic-base-url`

Persistent fix for a pinned self-host instance whose LLM gateway sends every
Anthropic-compatible provider's key to `api.anthropic.com`.

Apply it when you do **not** want to move off your pinned image tag.

## Symptom

A model on an Anthropic-compatible provider fails every turn:

```
minimax-coding-plan: invalid x-api-key. Check the provider credentials,
or switch to another model.
```

The gateway log shows the wrong host, and the upstream `request_id` is
Anthropic's (`req_011C…`), not the provider's:

```
[gateway] · req_… upstream_attempt { provider: "minimax-coding-plan",
  kind: "anthropic", baseUrl: "https://api.anthropic.com/v1" }
[llm-gateway] upstream error frame from minimax-coding-plan:
  "invalid x-api-key" (code 401)  url: "https://api.anthropic.com/v1/messages"
```

## Cause

`apps/api/src/llm-gateway/models/provider-registry.ts`:

```ts
const baseUrl =
  kind === 'anthropic' ? ANTHROPIC_BASE_URL : provider.api || BASE_URL_FALLBACKS[providerId];
```

`kind` comes from the models.dev `npm` field via `providerKindForNpm()`, so it
names a **wire protocol**, not a host. Pinning the whole `anthropic` kind to
`ANTHROPIC_BASE_URL` discards the provider's own catalog `api`.

Eight catalog providers use `@ai-sdk/anthropic`. Seven of them are third
parties with their own hosts, and all seven were misrouted:

| provider | catalog `api` | resolved before fix |
| --- | --- | --- |
| `anthropic` | *(none published)* | `https://api.anthropic.com/v1` ✅ |
| `minimax` | `https://api.minimax.io/anthropic/v1` | `https://api.anthropic.com/v1` ❌ |
| `minimax-coding-plan` | `https://api.minimax.io/anthropic/v1` | `https://api.anthropic.com/v1` ❌ |
| `minimax-cn` | `https://api.minimaxi.com/anthropic/v1` | `https://api.anthropic.com/v1` ❌ |
| `minimax-cn-coding-plan` | `https://api.minimaxi.com/anthropic/v1` | `https://api.anthropic.com/v1` ❌ |
| `kimi-for-coding` | `https://api.kimi.com/coding/v1` | `https://api.anthropic.com/v1` ❌ |
| `freemodel` | `https://cc.freemodel.dev/v1` | `https://api.anthropic.com/v1` ❌ |
| `subconscious` | `https://api.subconscious.dev/v1` | `https://api.anthropic.com/v1` ❌ |

The fix reads the catalog `api` first and keeps `ANTHROPIC_BASE_URL` as the
fallback, so genuine Anthropic is unchanged — models.dev publishes no `api`
for the `anthropic` entry.

`resolveCatalogUpstream()` is the only BYOK base-URL resolver in the platform,
and it lives in `kortix-api`. The standalone `llm-gateway` container asks
`kortix-api` for descriptors over `POST /internal/gateway/resolve-upstream`, so
patching `kortix-api` fixes both request paths.

## Why editing the file inside a container does not hold

Two independent reasons, both worth knowing:

1. **There is more than one API container.** When `KORTIX_DOMAIN` is set, the
   generated Compose file gives `kortix-api` `deploy.replicas: 2`
   (`PROD_APP_REPLICAS` in `apps/cli/src/self-host/compose-assets.ts`). Patching
   `…-kortix-api-1` leaves `…-kortix-api-2` serving the old code, and Caddy
   balances across both.
2. **A container's writable layer is disposable.** `docker restart` keeps it,
   but every recreate does not: `docker compose up -d`, `kortix self-host
   start`, and the nightly updater's start-first roll all replace the container
   from the image.

Note also: the API image runs TypeScript **source** directly — `WORKDIR
/app/apps/api`, `CMD ["bun", "run", "src/index.ts"]`. There is no bundle to
find. `/app/apps/api/src/**` *is* the executed code; the earlier patch simply
did not reach every container, and would not have outlived the next recreate.

## What the script does

1. Reads `API_IMAGE` from the instance `.env`
   (`~/.config/kortix/self-host/<instance>/.env`).
2. Pins that exact image by ID under a local tag and builds a derived image
   whose only change is the one-line source fix. The build asserts the buggy
   line is present **before** and the fixed line is present **after**, so it can
   never ship an unpatched image silently.
3. Points `API_IMAGE` at the derived tag and sets `KORTIX_IMAGE_PULL=never`
   (the derived image exists only on this host; without this,
   `docker compose pull` fails with `manifest unknown` and the nightly updater
   aborts the run).
4. Recreates `kortix-api` — every replica — and waits for health.
5. Verifies each running container: greps the patched line and calls the real
   `resolveCatalogUpstream()` inside the container to print the base URLs it
   would dial.

`.env` is backed up to `.env.bak.<timestamp>` before any change, and the
original image reference is recorded in
`<instance-dir>/.kortix-hotfix-anthropic-base-url`.

## Usage

```bash
curl -fsSL https://raw.githubusercontent.com/usunrise88/suna/claude/kortix-bug-fix-persistent-wguu22/self-host/hotfixes/anthropic-base-url/apply.sh -o apply.sh
chmod +x apply.sh
./apply.sh
```

Run it as the user that owns the instance (the one whose
`~/.config/kortix/self-host` holds it) and that can reach the Docker socket.
Options:

```
./apply.sh --status      # report only, change nothing
./apply.sh --revert      # restore the original image
./apply.sh --dir /root/.config/kortix/self-host/default
./apply.sh --instance prod
```

## What it survives

| event | fix survives | why |
| --- | --- | --- |
| `docker restart` | yes | the fix is in the image |
| `docker compose up -d` / `restart: unless-stopped` | yes | `.env` still names the patched image |
| host reboot | yes | same |
| `docker compose down && up` | yes | same |
| nightly auto-updater (`KORTIX_AUTO_UPDATE=true`) | yes | `updater.sh` only reads `.env`; it never rewrites `API_IMAGE`, and `KORTIX_IMAGE_PULL=never` skips its pull |
| `kortix self-host start` | yes | `start` preserves the existing `API_IMAGE` |
| `kortix self-host update` / `configure` / `init` | **no** | these call `applyImagesForTag()`, which rewrites `API_IMAGE` to the official tag |
| `docker image rm` of the patched tag | **no** | `kortix-api` then fails to start; re-run `./apply.sh` |

After any `kortix self-host update|configure|init`, re-run `./apply.sh`. It is
idempotent and re-derives from the new base image.

## Verifying by hand

```bash
# 1. Which image is each API container on?
docker ps --filter name=kortix-api --format '{{.Names}}\t{{.Image}}'

# 2. Is the source patched in every one of them?
for c in $(docker ps -q --filter name=kortix-api); do
  docker exec "$c" grep -n "provider.api || ANTHROPIC_BASE_URL" \
    /app/apps/api/src/llm-gateway/models/provider-registry.ts
done

# 3. What host would the resolver actually dial? (no network, no credentials)
docker exec "$(docker ps -q --filter name=kortix-api | head -n1)" bun -e '
  const m = await import("/app/apps/api/src/llm-gateway/models/provider-registry.ts");
  for (const id of ["anthropic", "minimax-coding-plan", "kimi-for-coding"])
    console.log(id, m.resolveCatalogUpstream(id)?.baseUrl);'
```

Then run a real turn on the affected model and confirm the gateway log shows
the provider's own host in `upstream_attempt`.

## Rolling back

```bash
./apply.sh --revert
docker image rm kortix-api-hotfix-anthropic-base-url:<tag>   # optional
```

`--revert` restores `API_IMAGE`, restores or removes `KORTIX_IMAGE_PULL`, and
recreates `kortix-api`.
