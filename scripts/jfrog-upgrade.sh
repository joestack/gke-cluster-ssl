#!/usr/bin/env bash
# jfrog-upgrade.sh - upgrade jfrog-platform on GKE while new releases are only
# available authenticated (post-open-ai).
#
# Flow: authenticated source (repo21) -> this machine -> private mirror
# (e.g. a docker repo on solengeu) -> GKE pulls only from the mirror.
#
# Needs: terraform apply with mirror_enable=true (writes generated/*.yaml and
# generated/upgrade.env) and scripts/credentials.env (see the .example file).
#
# Usage:  scripts/jfrog-upgrade.sh <step>
#   preflight  check tools, credentials, logins, cluster access
#   chart      download the target chart from the authenticated chart repo
#              (with aiml_enable=true also the Bridge chart, with mcp_enable=true Wingman)
#   images     render the chart with generated values -> list of images
#              (with aiml_enable / mcp_enable including the Bridge / Wingman images)
#   mirror     pull/tag/push every image to the mirror (skips ones already there)
#   secret     create or update the image pull secret in the cluster
#   backup     create an on-demand Cloud SQL backup
#   upgrade    server-side dry run, then helm upgrade with automatic rollback
#   bridge     upgrade the Bridge release (aiml_enable=true) from the mirror
#   wingman    pg_dump, then upgrade the Wingman release (mcp_enable=true) from the mirror
#   verify     pods ready, helm status, platform health
#   cleanup    delete the on-demand backup once the upgrade is confirmed good
#   rollback   helm rollback to the previous revision (database is NOT rolled back)
#   all        preflight, chart, images, mirror, secret, backup, upgrade, verify
#              (Bridge and Wingman are NOT upgraded by 'all' - run their steps on purpose)
#
# Env: ASSUME_YES=1 skips confirmations - DRY_RUN=1 prints instead of changing
#      PLATFORM=linux/amd64 (GKE nodes; an Apple-silicon Mac is arm64)
#      PRUNE_LOCAL=1 removes pulled images after pushing (saves disk)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK_DIR:-$ROOT/generated/upgrade-work}"   # generated/ is gitignored
mkdir -p "$WORK"
trap 'rm -f "$WORK"/*-values.yaml' EXIT   # values of the running releases contain keys

log()  { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Load KEY=VALUE files. Variables already set in the environment win.
load_env() {
  local f="$1" line k v
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    v="${v%\"}"; v="${v#\"}"
    if [ -z "${!k:-}" ]; then export "$k=$v"; fi
  done < "$f"
}

load_env "$ROOT/scripts/credentials.env"
[ -f "$ROOT/generated/upgrade.env" ] || die "generated/upgrade.env missing - run 'terraform apply' first."
load_env "$ROOT/generated/upgrade.env"

: "${SRC_CHART_REPO:=https://entplus.jfrog.io/artifactory/helm-releases-local}"
: "${SRC_REGISTRY:=entplus.jfrog.io/docker-releases-virtual}"
: "${PLATFORM:=linux/amd64}"
SRC_HOST="${SRC_REGISTRY%%/*}"
DEST="${MIRROR_HOST}/${MIRROR_REPO}"
DRY_RUN="${DRY_RUN:-0}"
BRIDGE_RELEASE="${BRIDGE_RELEASE:-jfrog-bridge}"
WINGMAN_RELEASE="${WINGMAN_RELEASE:-wingman}"
WINGMAN_NAMESPACE="${WINGMAN_NAMESPACE:-wingman}"
BRIDGE_ENABLED=false; [ "${AIML_ENABLE:-false}" = true ] && BRIDGE_ENABLED=true
WINGMAN_ENABLED=false; [ "${MCP_ENABLE:-false}" = true ] && WINGMAN_ENABLED=true
SUBAPPS=""   # separate charts that live next to the platform
[ "$BRIDGE_ENABLED" = true ] && SUBAPPS="$SUBAPPS bridge"
[ "$WINGMAN_ENABLED" = true ] && SUBAPPS="$SUBAPPS wingman"

run() { if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }

confirm() {
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  local a; read -r -p "$1 [y/N] " a; [ "$a" = y ] || [ "$a" = Y ]
}

need_creds() {
  local v missing=""
  for v in REL_USER REL_TOKEN SOLENGEU_USER SOLENGEU_TOKEN; do
    [ -n "${!v:-}" ] || missing="$missing $v"
  done
  [ -z "$missing" ] || die "missing credentials:$missing (see scripts/credentials.env.example)"
}

need_mirror() {
  [ "${MIRROR_ENABLE:-false}" = true ] || die "mirror_enable is false. Set mirror_enable=true and mirror_repo in terraform.tfvars, then 'terraform apply'."
  [ -n "${MIRROR_REPO:-}" ] || die "mirror_repo is empty in terraform.tfvars."
}

values_args() {
  local f
  for f in base-values db-values ingress-values xtra-values runtime-values; do
    [ -f "$ROOT/generated/$f.yaml" ] && printf '%s\n' "-f" "$ROOT/generated/$f.yaml"
  done
  return 0
}

chart_file() {
  [ -f "$WORK/chart-version" ] || die "no chart yet - run the 'chart' step."
  echo "$WORK/jfrog-platform-$(cat "$WORK/chart-version").tgz"
}

# ---------------------------------------------------------------------------
step_preflight() {
  log "preflight"
  local t; for t in docker helm kubectl gcloud python3 curl; do
    command -v "$t" >/dev/null || die "$t not found in PATH"
  done
  need_creds; need_mirror
  printf '%s' "$REL_TOKEN"      | docker login "$SRC_HOST"   -u "$REL_USER"      --password-stdin >/dev/null \
    || die "login to $SRC_HOST failed (REL_USER must be the login name, token must be a repo21 reference token)"
  printf '%s' "$SOLENGEU_TOKEN" | docker login "$MIRROR_HOST" -u "$SOLENGEU_USER" --password-stdin >/dev/null \
    || die "login to $MIRROR_HOST failed"
  helm repo add repo21 "$SRC_CHART_REPO" --username "$REL_USER" --password "$REL_TOKEN" --force-update >/dev/null
  helm repo update repo21 >/dev/null
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" --project "$PROJECT_ID" >/dev/null 2>&1 \
    || die "cannot get cluster credentials - run 'gcloud auth login'"
  kubectl get ns "$NAMESPACE" >/dev/null || die "namespace $NAMESPACE not reachable"
  echo "ok: tools, logins, chart repo, cluster"
}

step_chart() {
  log "chart"
  need_creds
  helm repo add repo21 "$SRC_CHART_REPO" --username "$REL_USER" --password "$REL_TOKEN" --force-update >/dev/null
  helm repo update repo21 >/dev/null
  local v="${CHART_VERSION:-}"
  if [ -z "$v" ]; then
    v="$(helm search repo repo21/jfrog-platform -o json | python3 -c 'import sys,json;print(json.load(sys.stdin)[0]["version"])')"
    echo "newest on chart repo: $v"
  fi
  helm pull repo21/jfrog-platform --version "$v" -d "$WORK" >/dev/null
  echo "$v" > "$WORK/chart-version"
  local cur; cur="$(helm list -n "$NAMESPACE" -f "^${RELEASE}\$" -o json 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d[0]["chart"] if d else "none")' 2>/dev/null || echo unknown)"
  echo "deployed: $cur  ->  target: jfrog-platform-$v"
  local app; for app in $SUBAPPS; do sub_chart "$app"; done
}

# ---- separate charts: bridge (aiml_enable), wingman (mcp_enable) -------------
sub_release() { case "$1" in bridge) echo "$BRIDGE_RELEASE" ;; wingman) echo "$WINGMAN_RELEASE" ;; esac; }
sub_ns()      { case "$1" in bridge) echo "$NAMESPACE" ;; wingman) echo "$WINGMAN_NAMESPACE" ;; esac; }
sub_timeout() { case "$1" in bridge) echo 10m ;; wingman) echo 15m ;; esac; }

# helm --set arguments, one per line. image.tag=null drops the pin of the running
# release so the chart's own tag wins. The Wingman chart ignores global.imageRegistry
# for most of its images, so every registry is set explicitly.
sub_sets() {
  case "$1" in
    bridge)
      printf '%s\n' --set image.tag=null --set "global.imageRegistry=$DEST" ;;
    wingman)
      printf '%s\n' --set image.tag=null --set "image.registry=$DEST" \
        --set "router.image.registry=$DEST" --set "observability.image.registry=$DEST" \
        --set "postgresql.image.registry=$DEST" --set "initContainers.image.registry=$DEST" ;;
  esac
  # The Wingman templates copy the list verbatim into the pod spec, so it needs the
  # object form ({name: ...}); a plain string fails the real apply (not the dry run).
  case "$1" in
    wingman) printf '%s\n' --set "global.imagePullSecrets[0].name=$IMAGE_PULL_SECRET" ;;
    *)       printf '%s\n' --set "global.imagePullSecrets[0]=$IMAGE_PULL_SECRET" ;;
  esac
}

sub_chart() {
  local app="$1" v src=repo21 vv; vv="$(echo "$app" | tr a-z A-Z)_CHART_VERSION"; v="${!vv:-}"
  if ! helm search repo "repo21/$app" -o json | grep -q '"name"'; then
    warn "no $app chart on $SRC_CHART_REPO - falling back to the public chart repo (charts.jfrog.io)"
    helm repo add jfrog-public https://charts.jfrog.io --force-update >/dev/null
    helm repo update jfrog-public >/dev/null
    src=jfrog-public
  fi
  [ -n "$v" ] || v="$(helm search repo "$src/$app" -o json | python3 -c 'import sys,json;print(json.load(sys.stdin)[0]["version"])')"
  helm pull "$src/$app" --version "$v" -d "$WORK" >/dev/null
  echo "$v" > "$WORK/$app-chart-version"
  local cur; cur="$(helm list -n "$(sub_ns "$app")" -f "^$(sub_release "$app")\$" -o json 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d[0]["chart"] if d else "none")' 2>/dev/null || echo unknown)"
  echo "$app deployed: $cur  ->  target: $app-$v  (from $src)"
}

# Render a separate chart with the running release's values so every image points
# at the mirror. Output goes to stdout. The values file holds secrets and is removed.
sub_render() {
  local app="$1" rel ns chart vf rc=0 sets=()
  rel="$(sub_release "$app")"; ns="$(sub_ns "$app")"
  [ -f "$WORK/$app-chart-version" ] || die "no $app chart yet - run the 'chart' step."
  chart="$WORK/$app-$(cat "$WORK/$app-chart-version").tgz"; vf="$WORK/$app-values.yaml"
  while IFS= read -r l; do sets+=("$l"); done < <(sub_sets "$app")
  ( umask 077; : > "$vf" )
  if helm status "$rel" -n "$ns" >/dev/null 2>&1; then
    helm get values "$rel" -n "$ns" -o yaml > "$vf"
  else
    warn "release $rel not installed - rendering with chart defaults (images only)"
  fi
  helm template "$rel" "$chart" -n "$ns" -f "$vf" "${sets[@]}" 2> "$WORK/render.err" || rc=$?
  rm -f "$vf"
  [ "$rc" = 0 ] || { cat "$WORK/render.err" >&2; die "$app chart does not render"; }
}

# Server-side dry run, confirmation, then helm upgrade with automatic rollback.
sub_upgrade() {
  local app="$1" rel ns chart vf safety="--atomic" sets=()
  rel="$(sub_release "$app")"; ns="$(sub_ns "$app")"
  helm status "$rel" -n "$ns" >/dev/null 2>&1 \
    || die "release $rel not installed in $ns. Install it once by hand (README), this script only upgrades it."
  [ -f "$WORK/$app-chart-version" ] || die "no $app chart yet - run the 'chart' step."
  chart="$WORK/$app-$(cat "$WORK/$app-chart-version").tgz"; vf="$WORK/$app-values.yaml"
  helm upgrade --help 2>/dev/null | grep -q -- '--rollback-on-failure' && safety="--rollback-on-failure"
  while IFS= read -r l; do sets+=("$l"); done < <(sub_sets "$app")
  ( umask 077; : > "$vf" ); helm get values "$rel" -n "$ns" -o yaml > "$vf"
  echo "server-side dry run ..."
  helm upgrade "$rel" "$chart" -n "$ns" -f "$vf" "${sets[@]}" --dry-run=server >/dev/null
  echo "dry run ok"
  confirm "Upgrade $rel in $ns to $(basename "$chart" .tgz)?" || die "aborted"
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] helm upgrade $rel ... $safety"; return; fi
  helm upgrade "$rel" "$chart" -n "$ns" -f "$vf" "${sets[@]}" "$safety" --timeout "$(sub_timeout "$app")"
}

step_images() {
  log "images"
  need_mirror
  local chart; chart="$(chart_file)"
  local vals=(); while IFS= read -r l; do vals+=("$l"); done < <(values_args)
  [ "${#vals[@]}" -gt 0 ] || die "no generated/*.yaml found - run 'terraform apply'."
  helm template "$RELEASE" "$chart" -n "$NAMESPACE" "${vals[@]}" > "$WORK/rendered.yaml" 2> "$WORK/render.err" \
    || { cat "$WORK/render.err" >&2; die "chart does not render with the generated values (see message above)"; }
  # image: lines, quotes and indentation removed
  grep -E '^[[:space:]]*(- )?image:' "$WORK/rendered.yaml" | sed 's/.*image:[[:space:]]*//;s/"//g;s/^[[:space:]]*//' | sort -u > "$WORK/images.raw"
  rm -f "$WORK/rendered.yaml"   # contains keys and passwords
  local xray_tag; xray_tag="$(sed -n 's#^'"$DEST"'/jfrog/xray-server:##p' "$WORK/images.raw" | head -1)"
  : > "$WORK/images.txt"
  local img path
  while IFS= read -r img; do
    case "$img" in
      "$DEST"/*) path="${img#"$DEST"/}" ;;
      jfrog/xray-jas-*) # tag comes from the Xray version at runtime
        [ -n "$xray_tag" ] || die "cannot derive the JAS image tag: xray-server not in the rendered chart"
        path="$img:$xray_tag" ;;
      *) warn "image not covered by the mirror, skipped: $img"; continue ;;
    esac
    echo "$path" >> "$WORK/images.txt"
  done < "$WORK/images.raw"
  local app n0
  for app in $SUBAPPS; do
    sub_render "$app" | grep -E '^[[:space:]]*(- )?image:' | sed 's/.*image:[[:space:]]*//;s/"//g;s/^[[:space:]]*//' | sort -u > "$WORK/$app-images.raw"
    n0="$(sort -u "$WORK/images.txt" | wc -l | tr -d ' ')"
    while IFS= read -r img; do
      case "$img" in
        "$DEST"/*) echo "${img#"$DEST"/}" >> "$WORK/images.txt" ;;
        *) warn "$app image not covered by the mirror, skipped: $img" ;;
      esac
    done < "$WORK/$app-images.raw"
    rm -f "$WORK/$app-images.raw"
    echo "$app: $(( $(sort -u "$WORK/images.txt" | wc -l) - n0 )) additional images"
  done
  sort -u -o "$WORK/images.txt" "$WORK/images.txt"
  echo "$(wc -l < "$WORK/images.txt" | tr -d ' ') images -> $WORK/images.txt"
}

step_mirror() {
  log "mirror $SRC_REGISTRY -> $DEST ($PLATFORM)"
  need_creds; need_mirror
  [ -s "$WORK/images.txt" ] || die "no image list - run the 'images' step."
  if [ "$DRY_RUN" != 1 ]; then
    printf '%s' "$REL_TOKEN"      | docker login "$SRC_HOST"   -u "$REL_USER"      --password-stdin >/dev/null
    printf '%s' "$SOLENGEU_TOKEN" | docker login "$MIRROR_HOST" -u "$SOLENGEU_USER" --password-stdin >/dev/null
  fi
  local path src dst n=0 skipped=0 failed=""
  while IFS= read -r path; do
    src="$SRC_REGISTRY/$path"; dst="$DEST/$path"
    if docker manifest inspect "$dst" >/dev/null 2>&1; then
      skipped=$((skipped+1)); echo "  skip (already mirrored) $path"; continue
    fi
    echo "  $path"
    if [ "$DRY_RUN" = 1 ]; then echo "  [dry-run] $src -> $dst"; continue; fi
    if docker pull --platform "$PLATFORM" "$src" >/dev/null && docker tag "$src" "$dst" && docker push "$dst" >/dev/null; then
      n=$((n+1))
      if [ "${PRUNE_LOCAL:-0}" = 1 ]; then docker rmi "$src" "$dst" >/dev/null 2>&1 || true; fi
    else
      failed="$failed $path"; warn "failed: $path"
    fi
  done < "$WORK/images.txt"
  echo "mirrored: $n, already present: $skipped"
  if [ -n "$failed" ]; then
    printf 'FAILED images:\n'; for path in $failed; do echo "  $path"; done
    die "not all images are on the mirror. A missing tag usually means it was removed upstream: pick another chart version or override that image."
  fi
}

step_secret() {
  log "pull secret $IMAGE_PULL_SECRET in $NAMESPACE"
  need_creds
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] kubectl apply secret $IMAGE_PULL_SECRET"; return; fi
  kubectl create secret docker-registry "$IMAGE_PULL_SECRET" \
    --docker-server="$MIRROR_HOST" --docker-username="$SOLENGEU_USER" --docker-password="$SOLENGEU_TOKEN" \
    -n "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "ok"
  step_wingman_secret
}

step_backup() {
  log "Cloud SQL backup of $SQL_INSTANCE"
  [ "$DRY_RUN" = 1 ] && { echo "[dry-run] gcloud sql backups create"; return; }
  gcloud sql backups create --instance "$SQL_INSTANCE" --project "$PROJECT_ID" \
    --description "pre-upgrade $(date +%F) (delete after a successful upgrade)" >/dev/null
  gcloud sql backups list --instance "$SQL_INSTANCE" --project "$PROJECT_ID" --filter="type=ON_DEMAND" \
    --sort-by=~windowStartTime --limit 1 --format='value(id)' > "$WORK/backup-id"
  echo "backup id: $(cat "$WORK/backup-id")"
}

step_upgrade() {
  log "upgrade"
  need_mirror
  local chart; chart="$(chart_file)"
  local vals=(); while IFS= read -r l; do vals+=("$l"); done < <(values_args)
  local safety="--atomic"
  helm upgrade --help 2>/dev/null | grep -q -- '--rollback-on-failure' && safety="--rollback-on-failure"
  echo "server-side dry run ..."
  helm upgrade --install "$RELEASE" "$chart" -n "$NAMESPACE" "${vals[@]}" --dry-run=server >/dev/null
  echo "dry run ok"
  confirm "Upgrade $RELEASE to $(basename "$chart" .tgz)? (a database backup should exist)" || die "aborted"
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] helm upgrade ... $safety --timeout 40m"; return; fi
  helm upgrade --install "$RELEASE" "$chart" -n "$NAMESPACE" "${vals[@]}" "$safety" --timeout 40m
}

step_bridge() {
  log "bridge ($BRIDGE_RELEASE)"
  need_mirror
  [ "$BRIDGE_ENABLED" = true ] || die "aiml_enable is false - nothing to do."
  sub_upgrade bridge
}

step_wingman() {
  log "wingman ($WINGMAN_RELEASE in $WINGMAN_NAMESPACE)"
  need_mirror
  [ "$WINGMAN_ENABLED" = true ] || die "mcp_enable is false - nothing to do."
  step_wingman_secret
  # Wingman keeps its data in a bundled PostgreSQL - dump it before touching anything.
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] pg_dump wingman-postgresql-0 -> $WORK/wingman-backup.sql"
  else
    ( umask 077
      kubectl exec -n "$WINGMAN_NAMESPACE" "$WINGMAN_RELEASE-postgresql-0" -- sh -c \
        'PGPASSWORD="$(cat "$POSTGRES_PASSWORD_FILE")" pg_dump -h 127.0.0.1 -U "$POSTGRES_USER" "$POSTGRES_DATABASE"' \
        > "$WORK/wingman-backup.sql" ) || die "pg_dump failed - not upgrading without a backup"
    [ -s "$WORK/wingman-backup.sql" ] || die "pg_dump produced an empty file"
    echo "database dump: $WORK/wingman-backup.sql ($(wc -c < "$WORK/wingman-backup.sql" | tr -d ' ') bytes)"
  fi
  sub_upgrade wingman
}

step_wingman_secret() {
  [ "$WINGMAN_ENABLED" = true ] || return 0
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run] kubectl apply secret $IMAGE_PULL_SECRET in $WINGMAN_NAMESPACE"; return; fi
  kubectl get ns "$WINGMAN_NAMESPACE" >/dev/null 2>&1 || return 0
  kubectl create secret docker-registry "$IMAGE_PULL_SECRET" \
    --docker-server="$MIRROR_HOST" --docker-username="$SOLENGEU_USER" --docker-password="$SOLENGEU_TOKEN" \
    -n "$WINGMAN_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "pull secret $IMAGE_PULL_SECRET in $WINGMAN_NAMESPACE: ok"
}

step_verify() {
  log "verify"
  helm history "$RELEASE" -n "$NAMESPACE" --max 2 | cut -c1-140
  local bad; bad="$(kubectl get pods -n "$NAMESPACE" --no-headers | awk '{split($2,a,"/"); if (a[1]!=a[2] && $3!="Completed") print $1,$2,$3}')"
  if [ -n "$bad" ]; then printf 'pods not ready:\n%s\n' "$bad"; else echo "all pods ready"; fi
  echo "ping:   $(curl -s -o /dev/null -w '%{http_code}' "$PLATFORM_URL/artifactory/api/system/ping")"
  echo "router: $(curl -s -o /dev/null -w '%{http_code}' "$PLATFORM_URL/router/api/v1/system/health")"
  # images not coming from the mirror (Bridge / Wingman show up here until their steps ran)
  kubectl get pods -n "$NAMESPACE" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' \
    | grep -v "$MIRROR_HOST" | grep -E 'releases-docker\.jfrog\.io' | cut -c1-160 \
    | sed 's/^/not from mirror: /' || true
  [ -z "$bad" ] || return 1
}

step_cleanup() {
  log "cleanup"
  if [ -f "$WORK/backup-id" ]; then
    local id; id="$(cat "$WORK/backup-id")"
    if confirm "Delete on-demand backup $id of $SQL_INSTANCE?"; then
      run gcloud sql backups delete "$id" --instance "$SQL_INSTANCE" --project "$PROJECT_ID" --quiet
      rm -f "$WORK/backup-id"
    fi
  else
    echo "no backup recorded by this script"
  fi
  rm -f "$WORK/images.raw" "$WORK/render.err" "$WORK"/*-values.yaml
}

step_rollback() {
  log "rollback"
  warn "helm restores the pods only. The database schema stays as migrated - restore the Cloud SQL backup too if the new version changed it."
  confirm "helm rollback $RELEASE to the previous revision?" || die "aborted"
  run helm rollback "$RELEASE" -n "$NAMESPACE" --wait --timeout 20m
}

case "${1:-}" in
  preflight) step_preflight ;;
  chart)     step_chart ;;
  images)    step_images ;;
  mirror)    step_mirror ;;
  secret)    step_secret ;;
  backup)    step_backup ;;
  upgrade)   step_upgrade ;;
  bridge)    step_bridge ;;
  wingman)   step_wingman ;;
  verify)    step_verify ;;
  cleanup)   step_cleanup ;;
  rollback)  step_rollback ;;
  all)       step_preflight; step_chart; step_images; step_mirror; step_secret; step_backup; step_upgrade; step_verify
             echo; echo "If everything looks good: scripts/jfrog-upgrade.sh cleanup" ;;
  *)         sed -n '2,/^set -euo/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 1 ;;
esac
