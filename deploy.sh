#!/usr/bin/env bash
# Usage: ./deploy.sh <dev|staging|prod> <command> [extra docker compose args]
# Examples:
#   ./deploy.sh dev up
#   ./deploy.sh dev up --profile tools
#   DEBUG=1 ./deploy.sh dev down        # verbose output in the terminal
#   ./deploy.sh prod logs -f postgres
#
# Logs: every run is appended to logs/deploy.log
#       (DEBUG lines always go to the file; DEBUG=1 also prints them)
set -euo pipefail
cd "$(dirname "$0")"

DEBUG="${DEBUG:-0}"
LOG_FILE="logs/deploy.log"T
mkdir -p logs

ENV="${1:-}"
CMD="${2:-}"

log() {
  local level="$1"; shift
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') [$level] [${ENV:-?}] $*"
  echo "$line" >> "$LOG_FILE"
  if [[ "$level" != "DEBUG" || "$DEBUG" == "1" ]]; then
    echo "$line" >&2
  fi
}

trap 'rc=$?; log ERROR "Failed with exit code $rc at line $LINENO"' ERR

if [[ ! "$ENV" =~ ^(dev|staging|prod)$ || -z "$CMD" ]]; then
  echo "Usage: $0 <dev|staging|prod> <up|down|ps|logs|restart|pull|config> [args]"
  exit 1
fi
shift 2

ENV_FILE="env/${ENV}.env"
OVERRIDE="docker-compose.${ENV}.yml"
[[ -f "$ENV_FILE" ]] || { log ERROR "Missing $ENV_FILE"; exit 1; }
[[ -f "$OVERRIDE" ]] || { log ERROR "Missing $OVERRIDE"; exit 1; }

COMPOSE=(docker compose --env-file "$ENV_FILE" -f docker-compose.yml -f "$OVERRIDE")

# ---------- helpers ----------
run() {
  log DEBUG "Executing: $*"
  local start=$SECONDS rc=0
  "$@" || rc=$?
  log DEBUG "Finished with exit code $rc in $((SECONDS - start))s"
  return "$rc"
}

snapshot() {
  log DEBUG "Containers ($1):"
  "${COMPOSE[@]}" ps -a --format 'table {{.Name}}\t{{.Service}}\t{{.Status}}' 2>&1 |
    while IFS= read -r l; do log DEBUG "  $l"; done
}

running_count() {
  "${COMPOSE[@]}" ps -q --status running 2>/dev/null | wc -l | tr -d ' '
}

k8s_count() {
  docker ps --format '{{.Names}}' 2>/dev/null | grep -c '^k8s_' || true
}

log INFO "Command: '$CMD' | env file: $ENV_FILE | override: $OVERRIDE"
log DEBUG "Docker context: $(docker context show 2>/dev/null || echo unknown)"
log DEBUG "Compose version: $(docker compose version --short 2>/dev/null || echo unknown)"
log DEBUG "Project name: $(grep -E '^COMPOSE_PROJECT_NAME=' "$ENV_FILE" | cut -d= -f2 || true)"
log DEBUG "Extra args: ${*:-<none>}"

# ---------- commands ----------
case "$CMD" in
  up)
    PROFILES=()
    ARGS=()
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == "--profile" ]]; then PROFILES+=(--profile "$2"); shift 2
      else ARGS+=("$1"); shift; fi
    done
    log INFO "Scaling UP (starting services)..."
    log DEBUG "Profiles: ${PROFILES[*]:-<none>}"
    snapshot "before up"
    run "${COMPOSE[@]}" ${PROFILES[@]+"${PROFILES[@]}"} up -d ${ARGS[@]+"${ARGS[@]}"}
    snapshot "after up"
    log INFO "UP finished: $(running_count) container(s) running in this project"
    ;;

  down)
    if [[ "$ENV" == "prod" && "${1:-}" == "-v" ]]; then
      read -rp "This DELETES prod data volumes. Type 'prod' to confirm: " ok
      [[ "$ok" == "prod" ]] || { log WARN "Aborted by user"; exit 1; }
    fi
    log INFO "Scaling DOWN (stopping services)... currently running: $(running_count)"
    snapshot "before down"
    run "${COMPOSE[@]}" down "$@"
    snapshot "after down"

    left="$(running_count)"
    if [[ "$left" -gt 0 ]]; then
      log WARN "$left container(s) of this compose project are STILL running"
    else
      log INFO "DOWN finished: no compose containers left running"
    fi

    k8s="$(k8s_count)"
    if [[ "$k8s" -gt 0 ]]; then
      log WARN "$k8s Kubernetes container(s) (k8s_*) are still running."
      log WARN "deploy.sh manages Docker Compose only. Stop those with: kubectl scale deployment --all --replicas=0 -n <namespace>"
      log DEBUG "k8s containers: $(docker ps --format '{{.Names}}' | grep '^k8s_' | tr '\n' ' ')"
    fi
    ;;

  *)
    log INFO "Running pass-through command: $CMD"
    run "${COMPOSE[@]}" "$CMD" "$@"
    ;;
esac

log INFO "Done: '$CMD' completed successfully"