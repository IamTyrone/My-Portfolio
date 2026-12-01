#!/usr/bin/env bash
# Deploy entry point for the portfolio (voldermort.co.zw) on the dryback server.
#
# Installed at ~/portfolio/bin/ci-entry and bound to the CI deploy key as a
# forced command in ~/.ssh/authorized_keys, so that key can run this and
# nothing else. The command comes from SSH_ORIGINAL_COMMAND:
#
#   deploy   site <sha>   stdin: tar.gz with image.tar, stack.yml, site.env
#   redeploy site <sha>   put back a release whose image is still here
#   rollback site         Swarm's previous spec for the service
#   status   site
#
# Exits non-zero unless the requested commit is live, healthy on every
# replica, and answering through nginx. A release that fails after Swarm
# accepted it is rolled back before exiting.
#
# Source of truth: My-Portfolio deploy/server/ci-entry.sh (see deploy/README.md).
set -euo pipefail
umask 022

ROOT="$HOME/portfolio"
KEEP_IMAGES=5
CONVERGE_TIMEOUT=420
mkdir -p "$ROOT"
exec > >(tee -a "$ROOT/deploy.log") 2>&1

log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "${APP:-?}" "$*"; }
die() { log "FAILED: $*"; exit 1; }

read -r VERB APP SHA EXTRA <<<"${SSH_ORIGINAL_COMMAND:-}" || true
[ -z "${EXTRA:-}" ] || die "unexpected arguments: $SSH_ORIGINAL_COMMAND"

case "${APP:-}" in
  site) STACK=portfolio IMAGE_REPO=portfolio PORT=3300 HOST=voldermort.co.zw HEALTH=/api/health ;;
  *) die "unknown app '${APP:-}' (expected site)" ;;
esac
SERVICE="${STACK}_web"
APPDIR="$ROOT/$APP"
mkdir -p "$APPDIR"

need_sha() { [[ "${SHA:-}" =~ ^[0-9a-f]{40}$ ]] || die "a full 40-character commit SHA is required"; }

# Deploys never overlap with the ZFA, SheTradesFX and Glitch ones: they all
# share two CPUs with the APIs, and those scripts lock the same file.
mkdir -p "$HOME/frontends"
exec 9>"$HOME/frontends/.lock"
flock -w 900 9 || die "timed out waiting for another deploy to finish"

current_image() { docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$SERVICE" 2>/dev/null || true; }
update_state() { docker service inspect -f '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "$SERVICE" 2>/dev/null || true; }
update_message() { docker service inspect -f '{{if .UpdateStatus}}{{.UpdateStatus.Message}}{{end}}' "$SERVICE" 2>/dev/null || true; }
replicas() { docker service inspect -f '{{.Spec.Mode.Replicated.Replicas}}' "$SERVICE"; }

# Healthy containers of this service running exactly $1.
healthy_on() {
  docker ps --filter "label=com.docker.swarm.service.name=$SERVICE" --format '{{.Image}}|{{.Status}}' \
    | awk -F'|' -v img="$1" '$1 == img && $2 ~ /\(healthy\)/' | wc -l
}

wait_converged() { # image
  local want="$1" deadline=$(( $(date +%s) + CONVERGE_TIMEOUT )) state n r
  while :; do
    state="$(update_state)"
    case "$state" in
      rollback_started|rollback_paused|rollback_completed|paused)
        die "Swarm refused the release ($state): $(update_message)" ;;
    esac
    n="$(healthy_on "$want")"; r="$(replicas)"
    if [ "$state" != "updating" ] && [ "$n" -ge "$r" ] && [ "$(current_image)" = "$want" ]; then
      log "converged: $n/$r replicas healthy on $want"
      return 0
    fi
    [ "$(date +%s)" -lt "$deadline" ] || die "not healthy after ${CONVERGE_TIMEOUT}s (state=${state:-none}, healthy=$n/$r)"
    sleep 3
  done
}

# The new commit must answer on the published port (every replica, via the
# routing mesh) and, once the vhost exists, through nginx with the real Host.
verify_live() { # expected sha
  local want="$1" body i
  for i in 1 2 3 4; do
    body="$(curl -fsS --max-time 5 "http://127.0.0.1:$PORT$HEALTH")" || return 1
    grep -q "\"sha\":\"$want\"" <<<"$body" || { log "port $PORT answered with another release: $body"; return 1; }
  done
  if grep -qsE "server_name[^;]*[[:space:]]$HOST[;[:space:]]" /etc/nginx/sites-enabled/*; then
    body="$(curl -fsS --max-time 5 -H "Host: $HOST" -H "X-Forwarded-Proto: https" "http://127.0.0.1$HEALTH")" || {
      log "nginx did not answer for $HOST"; return 1; }
    grep -q "\"sha\":\"$want\"" <<<"$body" || { log "nginx served another release for $HOST: $body"; return 1; }
    log "live through nginx as $HOST"
  else
    log "no nginx vhost for $HOST yet; checked the container port only"
  fi
}

rollout() { # image stackfile
  local image="$1" stackfile="$2" before rendered
  before="$(current_image)"
  log "rolling out $image (was: ${before:-nothing})"
  [ -f "$APPDIR/site.env" ] || die "$APPDIR/site.env is missing; deploy once from GitHub to write it"
  # Trust the rendered stack, not the file: compose interpolation once turned
  # an image into "lms:<sha>" on the ZFA side.
  rendered="$(IMAGE="$image" docker stack config -c "$stackfile")" || die "stack file does not render"
  grep -qxE "[[:space:]]*image: \"?${image}\"?" <<<"$rendered" || die "stack file does not render image $image"
  IMAGE="$image" docker stack deploy --resolve-image never --detach=true -c "$stackfile" "$STACK"
  wait_converged "$image"
  if ! verify_live "$SHA"; then
    if [ -n "$before" ] && [ "$before" != "$image" ]; then
      log "verification failed; rolling back to $before"
      docker service rollback --detach=true "$SERVICE" >/dev/null || true
      wait_converged "$before" || true
    fi
    die "release $SHA did not verify"
  fi
  printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$SHA" "$VERB" >> "$APPDIR/releases.log"
  log "✓ $APP is live on $SHA"
}

prune_images() {
  local inuse prev
  inuse="$(current_image)"
  prev="$(docker service inspect -f '{{if .PreviousSpec}}{{.PreviousSpec.TaskTemplate.ContainerSpec.Image}}{{end}}' "$SERVICE" 2>/dev/null || true)"
  docker image ls "$IMAGE_REPO" --format '{{.CreatedAt}}|{{.Repository}}:{{.Tag}}' | sort -r | cut -d'|' -f2 \
    | tail -n +$(( KEEP_IMAGES + 1 )) | while read -r ref; do
        { [ "$ref" = "$inuse" ] || [ "$ref" = "$prev" ]; } && continue
        docker image rm "$ref" >/dev/null 2>&1 && log "pruned $ref" || true
      done
  find "$APPDIR" -maxdepth 1 -name 'stack.*.yml' -mtime +60 -delete 2>/dev/null || true
}

case "${VERB:-}" in
  deploy)
    need_sha
    tmp="$(mktemp -d "$APPDIR/incoming.XXXXXX")"
    trap 'rm -rf "$tmp"' EXIT
    log "receiving release $SHA"
    tar -xzf - -C "$tmp" --no-same-owner --no-same-permissions image.tar stack.yml site.env || die "could not unpack the release bundle"
    docker load -i "$tmp/image.tar" | tail -n 1
    docker image inspect "$IMAGE_REPO:$SHA" >/dev/null 2>&1 || die "the bundle does not contain $IMAGE_REPO:$SHA"
    grep -qE '^\s*image:\s*\$\{IMAGE' "$tmp/stack.yml" || die "stack.yml must take its image from \${IMAGE}"
    # Only NAME=value lines, so a mangled file cannot smuggle anything else in.
    grep -qvE '^([A-Z_][A-Z0-9_]*=.*)?$' "$tmp/site.env" && die "site.env has lines that are not NAME=value"
    install -m 600 "$tmp/site.env" "$APPDIR/site.env"
    install -m 644 "$tmp/stack.yml" "$APPDIR/stack.$SHA.yml"
    rollout "$IMAGE_REPO:$SHA" "$APPDIR/stack.$SHA.yml"
    install -m 644 "$APPDIR/stack.$SHA.yml" "$APPDIR/stack.yml"
    prune_images
    ;;
  redeploy)
    need_sha
    docker image inspect "$IMAGE_REPO:$SHA" >/dev/null 2>&1 \
      || die "$IMAGE_REPO:$SHA is no longer on the server (kept: $(docker image ls "$IMAGE_REPO" --format '{{.Tag}}' | tr '\n' ' '))"
    stackfile="$APPDIR/stack.$SHA.yml"
    [ -f "$stackfile" ] || stackfile="$APPDIR/stack.yml"
    rollout "$IMAGE_REPO:$SHA" "$stackfile"
    ;;
  rollback)
    before="$(current_image)"
    prev="$(docker service inspect -f '{{if .PreviousSpec}}{{.PreviousSpec.TaskTemplate.ContainerSpec.Image}}{{end}}' "$SERVICE")"
    [ -n "$prev" ] || die "Swarm has no previous version of $SERVICE"
    log "rolling back $before -> $prev"
    docker service rollback --detach=true "$SERVICE" >/dev/null
    SHA="${prev##*:}"
    wait_converged "$prev"
    verify_live "$SHA" || die "rolled back, but $prev does not verify"
    printf '%s %s rollback\n' "$(date -u +%FT%TZ)" "$SHA" >> "$APPDIR/releases.log"
    log "✓ $APP rolled back to $SHA"
    ;;
  status)
    echo "image:   $(current_image)"
    echo "update:  $(update_state) $(update_message)"
    docker service ps "$SERVICE" --filter desired-state=running --format '{{.Name}}  {{.Image}}  {{.CurrentState}}'
    echo "kept images:"; docker image ls "$IMAGE_REPO" --format '  {{.Tag}}  {{.CreatedSince}}'
    echo "recent releases:"; tail -n 10 "$APPDIR/releases.log" 2>/dev/null || true
    ;;
  *)
    die "unknown command '${VERB:-}' (deploy, redeploy, rollback, status)"
    ;;
esac
