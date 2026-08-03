#!/usr/bin/env bash
#
# Kortix self-host hotfix — "anthropic-base-url".
#
# Fixes: every catalog provider with `npm: "@ai-sdk/anthropic"` (kind
# `anthropic`) is routed to https://api.anthropic.com/v1 regardless of the
# provider's own `api` field, so a valid third-party key is presented to
# Anthropic and rejected with 401 `invalid x-api-key`.
#
# Affected providers (models.dev catalog): minimax, minimax-cn,
# minimax-coding-plan, minimax-cn-coding-plan, kimi-for-coding, freemodel,
# subconscious. Genuine `anthropic` is NOT affected — models.dev publishes no
# `api` for it, so it keeps resolving through the same hardcoded default.
#
# Mechanism: builds a derived image from the instance's own API image with the
# one-line source fix baked in, points API_IMAGE at it, and recreates the
# kortix-api service. The fix therefore lives in an image, not in a container's
# writable layer, so it survives `docker restart`, `docker compose up`, host
# reboots and the nightly auto-updater. See README.md for the full matrix.
#
# Usage:
#   ./apply.sh                 apply (default)
#   ./apply.sh --status        report current state, change nothing
#   ./apply.sh --revert        restore the original image
#   ./apply.sh --help
set -euo pipefail

HOTFIX_ID='anthropic-base-url'
TARGET_FILE='/app/apps/api/src/llm-gateway/models/provider-registry.ts'
BUGGY_LINE="kind === 'anthropic' ? ANTHROPIC_BASE_URL :"
FIXED_LINE="kind === 'anthropic' ? provider.api || ANTHROPIC_BASE_URL :"
API_SERVICE='kortix-api'
HEALTH_TIMEOUT_S=180

INSTANCE='default'
INSTANCE_EXPLICIT=0
INSTANCE_DIR=''
ACTION='apply'
RECREATE=1
PULL_GUARD=1

C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
fi

log()  { printf '  %s\n' "$*"; }
step() { printf '\n%s==>%s %s\n' "$C_BOLD" "$C_RESET" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
die()  { printf '\n  %sERROR%s %s\n\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Kortix self-host hotfix: anthropic-base-url

  apply.sh [options]

Options:
  --instance NAME    Self-host instance name (default: default; a single
                     existing instance is auto-detected).
  --dir PATH         Instance directory holding .env + docker-compose.yml.
                     Overrides --instance. Use this when the instance was
                     created by another user (e.g. root vs your login).
  --status           Print the current state and verify the running
                     containers. Changes nothing.
  --revert           Restore the original API_IMAGE and recreate kortix-api.
  --no-recreate      Build and rewrite .env, but do not touch containers.
  --no-pull-guard    Do not set KORTIX_IMAGE_PULL=never. Only use this if you
                     understand that `docker compose pull` then fails on the
                     locally built image.
  -h, --help         This text.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --instance) INSTANCE="${2:?--instance needs a value}"; INSTANCE_EXPLICIT=1; shift 2 ;;
    --instance=*) INSTANCE="${1#*=}"; INSTANCE_EXPLICIT=1; shift ;;
    --dir) INSTANCE_DIR="${2:?--dir needs a value}"; shift 2 ;;
    --dir=*) INSTANCE_DIR="${1#*=}"; shift ;;
    --status) ACTION='status'; shift ;;
    --revert) ACTION='revert'; shift ;;
    --no-recreate) RECREATE=0; shift ;;
    --no-pull-guard) PULL_GUARD=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

command -v docker >/dev/null 2>&1 || die 'docker is not on PATH.'
docker info >/dev/null 2>&1 || die 'cannot talk to the Docker daemon (try sudo, or check that it is running).'
docker compose version >/dev/null 2>&1 || die 'the `docker compose` plugin is not available.'

# ---------------------------------------------------------------- instance ---

config_root() {
  if [ -n "${KORTIX_SELF_HOST_CONFIG_DIR:-}" ]; then
    printf '%s\n' "$KORTIX_SELF_HOST_CONFIG_DIR"
  else
    printf '%s\n' "${HOME:-/root}/.config/kortix/self-host"
  fi
}

resolve_instance_dir() {
  if [ -n "$INSTANCE_DIR" ]; then
    # The CLI always lays instances out as <config-root>/<instance>, and the
    # Compose project name is derived from the instance name — so a --dir with
    # no --instance must take the name from the directory, not from the
    # 'default' placeholder (which would target the wrong Compose project).
    INSTANCE_DIR="${INSTANCE_DIR%/}"
    [ "$INSTANCE_EXPLICIT" = 0 ] && INSTANCE="$(basename "$INSTANCE_DIR")"
    return 0
  fi
  local root candidate found count
  root="$(config_root)"
  candidate="$root/$INSTANCE"
  if [ -f "$candidate/.env" ]; then INSTANCE_DIR="$candidate"; return 0; fi

  # Single-instance auto-detection: a `--instance` that does not exist is far
  # more often a naming guess than a real second instance.
  found=''; count=0
  if [ -d "$root" ]; then
    for candidate in "$root"/*/; do
      [ -f "${candidate}.env" ] || continue
      found="${candidate%/}"; count=$((count + 1))
    done
  fi
  if [ "$count" = 1 ]; then
    INSTANCE_DIR="$found"
    INSTANCE="$(basename "$INSTANCE_DIR")"
    return 0
  fi
  die "no self-host instance found under $root
        (looked for '$INSTANCE'; found $count instance(s))
        Pass --dir /path/to/instance, or re-run as the user that installed Kortix."
}

resolve_instance_dir
[ -d "$INSTANCE_DIR" ] || die "instance directory does not exist: $INSTANCE_DIR"
ENV_FILE="$INSTANCE_DIR/.env"
COMPOSE_FILE="$INSTANCE_DIR/docker-compose.yml"
STATE_FILE="$INSTANCE_DIR/.kortix-hotfix-$HOTFIX_ID"
[ -f "$ENV_FILE" ] || die "no .env in $INSTANCE_DIR"
[ -f "$COMPOSE_FILE" ] || die "no docker-compose.yml in $INSTANCE_DIR"

# Mirrors composeProject() in apps/cli/src/commands/self-host.ts.
PROJECT="$(printf 'kortix-%s' "$INSTANCE" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')"

compose() { docker compose --project-name "$PROJECT" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"; }

# --------------------------------------------------------------- .env edits ---

env_get() { grep -E "^$1=" "$2" 2>/dev/null | tail -n1 | cut -d= -f2- || true; }
env_has() { grep -qE "^$1=" "$2" 2>/dev/null; }

env_set() {
  local key="$1" value="$2" file="$3" tmp
  tmp="$(mktemp)"
  if env_has "$key" "$file"; then
    awk -v k="$key" -v v="$value" '
      index($0, k "=") == 1 { print k "=" v; next }
      { print }
    ' "$file" >"$tmp"
  else
    cat "$file" >"$tmp"
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
  fi
  # Truncate-and-write rather than mv: keeps the file's 0600 mode and inode.
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

env_unset() {
  local key="$1" file="$2" tmp
  tmp="$(mktemp)"
  grep -vE "^$key=" "$file" >"$tmp" || true
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

backup_env_once() {
  [ -n "${ENV_BACKED_UP:-}" ] && return 0
  local backup
  backup="$ENV_FILE.bak.$(date +%Y%m%d%H%M%S)"
  cp -p "$ENV_FILE" "$backup"
  ENV_BACKED_UP=1
  log "backed up .env -> $(basename "$backup")"
}

# ------------------------------------------------------------ verification ---

api_container_ids() { compose ps -q "$API_SERVICE" 2>/dev/null || true; }

wait_healthy() {
  local id="$1" waited=0 state
  while [ "$waited" -lt "$HEALTH_TIMEOUT_S" ]; do
    state="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || echo gone)"
    case "$state" in
      healthy|running) [ "$state" = healthy ] && return 0 ;;
      gone|exited|dead) return 1 ;;
    esac
    sleep 3; waited=$((waited + 3))
  done
  return 1
}

# The strongest available check: calls the REAL resolver inside the REAL
# running container and prints the base URL it would dial. Reads the seeded
# catalog only — no network, no credentials, no upstream request.
PROBE_JS='const m = await import("/app/apps/api/src/llm-gateway/models/provider-registry.ts");
for (const id of ["anthropic", "minimax-coding-plan", "minimax", "kimi-for-coding"]) {
  const u = m.resolveCatalogUpstream(id);
  console.log("     " + id.padEnd(24) + (u && "baseUrl" in u ? u.baseUrl : "(not resolvable)"));
}'

verify_containers() {
  local ids id patched=0 total=0
  ids="$(api_container_ids)"
  if [ -z "$ids" ]; then
    warn "no running $API_SERVICE container — start the stack, then re-run with --status"
    return 1
  fi
  for id in $ids; do
    total=$((total + 1))
    printf '  %s%s%s (%s)\n' "$C_DIM" "$(docker inspect --format '{{.Name}}' "$id" | sed 's|^/||')" "$C_RESET" "${id:0:12}"
    if docker exec "$id" grep -qF "$FIXED_LINE" "$TARGET_FILE" 2>/dev/null; then
      ok "source patched"
      patched=$((patched + 1))
    elif docker exec "$id" grep -qF "$BUGGY_LINE" "$TARGET_FILE" 2>/dev/null; then
      warn "source still UNPATCHED"
    else
      warn "cannot read $TARGET_FILE (unexpected image layout)"
    fi
    docker exec "$id" bun -e "$PROBE_JS" 2>/dev/null || warn "resolver probe unavailable in this container"
  done
  log "$patched/$total $API_SERVICE container(s) patched"
  [ "$patched" = "$total" ]
}

# ------------------------------------------------------------------ actions ---

print_header() {
  printf '\n%sKortix hotfix: %s%s\n' "$C_BOLD" "$HOTFIX_ID" "$C_RESET"
  printf '  %sinstance %s%s\n' "$C_DIM" "$C_RESET" "$INSTANCE"
  printf '  %sdir      %s%s\n' "$C_DIM" "$C_RESET" "$INSTANCE_DIR"
  printf '  %sproject  %s%s\n' "$C_DIM" "$C_RESET" "$PROJECT"
}

do_status() {
  print_header
  step 'Configuration'
  log "API_IMAGE          $(env_get API_IMAGE "$ENV_FILE")"
  log "KORTIX_IMAGE_PULL  $(env_get KORTIX_IMAGE_PULL "$ENV_FILE" || true)"
  if [ -f "$STATE_FILE" ]; then
    ok "hotfix state recorded: $STATE_FILE"
    sed 's/^/     /' "$STATE_FILE"
  else
    warn 'hotfix not recorded for this instance'
  fi
  step 'Running containers'
  if verify_containers; then
    printf '\n  %sHotfix is ACTIVE.%s\n\n' "$C_GREEN" "$C_RESET"
  else
    printf '\n  %sHotfix is NOT fully active.%s\n\n' "$C_YELLOW" "$C_RESET"
    return 1
  fi
}

do_apply() {
  print_header

  step 'Resolving the base image'
  local current base_ref
  current="$(env_get API_IMAGE "$ENV_FILE")"
  [ -n "$current" ] || die "API_IMAGE is not set in $ENV_FILE"

  if [ -f "$STATE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  if printf '%s' "$current" | grep -q "^kortix-api-hotfix-$HOTFIX_ID:"; then
    base_ref="${HOTFIX_BASE_IMAGE:-}"
    [ -n "$base_ref" ] || die "API_IMAGE already points at a hotfix image but $STATE_FILE has no base image recorded.
        Set API_IMAGE back to the official image (e.g. kortix/kortix-api:stable) and re-run."
    log "re-applying on top of the recorded base"
  else
    base_ref="$current"
  fi
  log "base image  $base_ref"

  if ! docker image inspect "$base_ref" >/dev/null 2>&1; then
    log "not present locally — pulling"
    docker pull "$base_ref" >/dev/null || die "cannot pull $base_ref"
  fi
  local base_id short pin_tag patched_tag
  base_id="$(docker image inspect --format '{{.Id}}' "$base_ref")"
  short="$(printf '%s' "${base_id#sha256:}" | cut -c1-12)"
  pin_tag="kortix-api-hotfix-base:$short"
  patched_tag="kortix-api-hotfix-$HOTFIX_ID:$short"
  log "base id     $base_id"

  step 'Building the patched image'
  # Pin the exact base by ID under a local tag: a bare image ID in `FROM` is
  # not accepted by every BuildKit version, and the moving `:stable` tag must
  # not be able to change under the build.
  docker tag "$base_id" "$pin_tag"
  docker build -t "$patched_tag" - <<DOCKERFILE
FROM $pin_tag
USER root
# One substitution, asserted before AND after: a catalog \`api\` must win for
# kind \`anthropic\` too. Fails the build (and therefore this script) if the
# expected source line is absent — never silently ships an unpatched image.
RUN set -eu \\
 && grep -qF "$BUGGY_LINE" $TARGET_FILE \\
 && sed -i "s@$BUGGY_LINE@$FIXED_LINE@" $TARGET_FILE \\
 && grep -qF "$FIXED_LINE" $TARGET_FILE
USER bun
LABEL com.kortix.hotfix="$HOTFIX_ID" \\
      com.kortix.hotfix.base="$base_ref" \\
      com.kortix.hotfix.base-id="$base_id"
DOCKERFILE
  ok "built $patched_tag"

  docker run --rm --entrypoint sh "$patched_tag" -c \
    "grep -n \"$FIXED_LINE\" $TARGET_FILE" | sed 's/^/     /'

  step 'Pointing the instance at the patched image'
  backup_env_once
  local prev_pull='__UNSET__'
  env_has KORTIX_IMAGE_PULL "$ENV_FILE" && prev_pull="$(env_get KORTIX_IMAGE_PULL "$ENV_FILE")"
  if [ -f "$STATE_FILE" ] && [ -n "${HOTFIX_PREV_IMAGE_PULL:-}" ]; then
    prev_pull="$HOTFIX_PREV_IMAGE_PULL"
  fi

  cat >"$STATE_FILE" <<STATE
# Written by self-host/hotfixes/$HOTFIX_ID/apply.sh — do not edit by hand.
HOTFIX_BASE_IMAGE=$base_ref
HOTFIX_BASE_IMAGE_ID=$base_id
HOTFIX_PATCHED_IMAGE=$patched_tag
HOTFIX_PREV_IMAGE_PULL=$prev_pull
HOTFIX_APPLIED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
STATE
  chmod 600 "$STATE_FILE"

  env_set API_IMAGE "$patched_tag" "$ENV_FILE"
  ok "API_IMAGE=$patched_tag"
  if [ "$PULL_GUARD" = 1 ]; then
    env_set KORTIX_IMAGE_PULL never "$ENV_FILE"
    ok 'KORTIX_IMAGE_PULL=never (the patched image exists only on this host)'
  else
    warn 'KORTIX_IMAGE_PULL left as-is — `docker compose pull` will fail on the local tag'
  fi

  if [ "$RECREATE" = 0 ]; then
    warn 'skipping container recreate (--no-recreate); run `docker compose up -d --no-deps kortix-api` yourself'
    return 0
  fi

  step "Recreating $API_SERVICE"
  compose up -d --no-deps "$API_SERVICE"
  local id all_ok=0
  for id in $(api_container_ids); do
    if wait_healthy "$id"; then
      ok "$(docker inspect --format '{{.Name}}' "$id" | sed 's|^/||') healthy"
    else
      warn "$(docker inspect --format '{{.Name}}' "$id" | sed 's|^/||') did not report healthy within ${HEALTH_TIMEOUT_S}s"
      all_ok=1
    fi
  done

  step 'Verifying'
  if verify_containers && [ "$all_ok" = 0 ]; then
    printf '\n  %sHotfix applied.%s Anthropic-compatible providers now dial their own host.\n' "$C_GREEN" "$C_RESET"
    printf '  %sRe-run this script after `kortix self-host update|configure|init` — those\n  commands rewrite API_IMAGE back to the official tag.%s\n\n' "$C_DIM" "$C_RESET"
  else
    die 'verification failed — see the output above. Roll back with: ./apply.sh --revert'
  fi
}

do_revert() {
  print_header
  [ -f "$STATE_FILE" ] || die "nothing to revert: $STATE_FILE not found"
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  [ -n "${HOTFIX_BASE_IMAGE:-}" ] || die "state file has no HOTFIX_BASE_IMAGE"

  step 'Restoring the original image reference'
  backup_env_once
  env_set API_IMAGE "$HOTFIX_BASE_IMAGE" "$ENV_FILE"
  ok "API_IMAGE=$HOTFIX_BASE_IMAGE"
  if [ "${HOTFIX_PREV_IMAGE_PULL:-__UNSET__}" = '__UNSET__' ]; then
    env_unset KORTIX_IMAGE_PULL "$ENV_FILE"
    ok 'KORTIX_IMAGE_PULL removed'
  else
    env_set KORTIX_IMAGE_PULL "$HOTFIX_PREV_IMAGE_PULL" "$ENV_FILE"
    ok "KORTIX_IMAGE_PULL=$HOTFIX_PREV_IMAGE_PULL"
  fi
  rm -f "$STATE_FILE"

  if [ "$RECREATE" = 1 ]; then
    step "Recreating $API_SERVICE"
    compose up -d --no-deps "$API_SERVICE"
  fi
  printf '\n  %sReverted.%s The patched image is still on disk: docker image rm %s\n\n' \
    "$C_GREEN" "$C_RESET" "${HOTFIX_PATCHED_IMAGE:-<none>}"
}

case "$ACTION" in
  apply)  do_apply ;;
  status) do_status ;;
  revert) do_revert ;;
esac
