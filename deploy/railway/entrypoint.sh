#!/usr/bin/env bash
# Railway entrypoint: prepare /data, then run dashboard (loopback), Caddy
# (public $PORT) and, optionally, the heartbeat loop. Runs as root only long
# enough to fix volume ownership, then every process runs as `sellbird`.
set -euo pipefail

: "${SELLBIRD_HOME:=/data}"
export SELLBIRD_HOME
APP=/app
RUN_AS=(setpriv --reuid=sellbird --regid=sellbird --init-groups --inh-caps=-all)
export HOME=/home/sellbird
export PATH="/home/sellbird/.local/bin:${PATH}"

die() { echo "[entrypoint] FATAL: $*" >&2; exit 64; }
log() { echo "[entrypoint] $*"; }

# ── 1. Required configuration (names only, never values) ──
: "${CLAUDE_CONFIG_DIR:=/data/.claude}"
export CLAUDE_CONFIG_DIR
if [[ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" && -z "${ANTHROPIC_API_KEY:-}" \
      && ! -s "$CLAUDE_CONFIG_DIR/.credentials.json" ]]; then
  die "no Claude login: set CLAUDE_CODE_OAUTH_TOKEN (from 'claude setup-token') or ANTHROPIC_API_KEY, or run 'claude login' once over railway ssh."
fi
if [[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" && -n "${ANTHROPIC_API_KEY:-}" ]]; then
  die "set only one of CLAUDE_CODE_OAUTH_TOKEN and ANTHROPIC_API_KEY."
fi
[[ -n "${DASHBOARD_BASIC_AUTH_USER:-}" ]] || die "DASHBOARD_BASIC_AUTH_USER is not set."
[[ "${DASHBOARD_BASIC_AUTH_HASH:-}" == \$2* ]] \
  || die "DASHBOARD_BASIC_AUTH_HASH must be a bcrypt hash (caddy hash-password)."
[[ -n "${PORT:-}" ]] || die "PORT is not set (Railway sets it)."
[[ "$PORT" != "5555" ]] || die "PORT 5555 is reserved for the loopback dashboard."

# ── 2. Volume ownership (Railway mounts volumes as root) ──
[[ -d "$SELLBIRD_HOME" ]] || die "$SELLBIRD_HOME is missing: attach the Railway volume there."
if [[ "$(id -u)" == "0" ]]; then
  chown -R sellbird:sellbird "$SELLBIRD_HOME"
else
  die "run the container as root (it drops to 'sellbird' itself)."
fi

# ── 3. First-boot seeding; never overwrites ──
seed() {  # seed <relative path>
  local src="$APP/defaults/$1" dst="$SELLBIRD_HOME/$1"
  if [[ ! -e "$dst" && ! -L "$dst" ]]; then
    "${RUN_AS[@]}" mkdir -p "$(dirname "$dst")"
    "${RUN_AS[@]}" cp "$src" "$dst"
    log "seeded $1"
  fi
}
for f in sellbird.yaml .env.example; do seed "$f"; done
for f in "$APP"/defaults/prompts/*.md "$APP"/defaults/skills/*.md; do
  seed "${f#"$APP"/defaults/}"
done
"${RUN_AS[@]}" mkdir -p "$SELLBIRD_HOME/data"
"${RUN_AS[@]}" mkdir -p "$CLAUDE_CONFIG_DIR"
chmod 700 "$CLAUDE_CONFIG_DIR"
# config.load_env() reads /app/.env (it searches next to the code); the image
# links that to $SELLBIRD_HOME/.env. Create it so the link never dangles.
if [[ ! -e "$SELLBIRD_HOME/.env" ]]; then
  "${RUN_AS[@]}" install -m 600 /dev/null "$SELLBIRD_HOME/.env"
fi

# ── 4. Gate cookie secret: env wins, else one generated and kept on the volume ──
if [[ -z "${SELLBIRD_GATE_SECRET:-}" ]]; then
  secret_file="$SELLBIRD_HOME/.gate-secret"
  if [[ ! -s "$secret_file" ]]; then
    (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$secret_file")
    log "generated a new gate secret (everyone must sign in again)"
  fi
  SELLBIRD_GATE_SECRET="$(cat "$secret_file")"
fi
[[ "$SELLBIRD_GATE_SECRET" =~ ^[0-9a-f]{32,}$ ]] \
  || die "SELLBIRD_GATE_SECRET must be at least 32 lowercase hex characters."
export SELLBIRD_GATE_SECRET
export SELLBIRD_GATE_MAX_AGE="${SELLBIRD_GATE_MAX_AGE:-43200}"
[[ "$SELLBIRD_GATE_MAX_AGE" =~ ^[0-9]+$ ]] || die "SELLBIRD_GATE_MAX_AGE must be seconds."

# ── 5. Processes ──
cd "$SELLBIRD_HOME"
declare -A NAME

"${RUN_AS[@]}" python -m sellbird dashboard --host 127.0.0.1 --port 5555 &
NAME[$!]=dashboard
log "dashboard starting on 127.0.0.1:5555 (its unlock link is the 'Open this link to unlock it' line below)"

# Wait for the dashboard before opening the public port.
for _ in $(seq 1 60); do
  python -c "import socket; socket.create_connection(('127.0.0.1', 5555), 1).close()" 2>/dev/null && break
  sleep 1
done

# Caddy gets only the variables it needs: no API keys in its environment.
env -i PATH="$PATH" HOME=/home/sellbird PORT="$PORT" \
  DASHBOARD_BASIC_AUTH_USER="$DASHBOARD_BASIC_AUTH_USER" \
  DASHBOARD_BASIC_AUTH_HASH="$DASHBOARD_BASIC_AUTH_HASH" \
  SELLBIRD_GATE_SECRET="$SELLBIRD_GATE_SECRET" \
  SELLBIRD_GATE_MAX_AGE="$SELLBIRD_GATE_MAX_AGE" \
  "${RUN_AS[@]}" caddy run --config "$APP/deploy/railway/Caddyfile" --adapter caddyfile &
NAME[$!]=caddy
log "caddy starting on 0.0.0.0:$PORT"

needs_setup() {
  "${RUN_AS[@]}" python -c "import sys; from sellbird.main import _needs_setup; sys.exit(0 if _needs_setup() else 1)"
}
if [[ "${SELLBIRD_AUTOSTART_HEARTBEAT:-0}" == "1" ]] && needs_setup; then
  log "WARNING: SELLBIRD_AUTOSTART_HEARTBEAT=1 but Sellbird isn't set up yet; heartbeat not started"
elif [[ "${SELLBIRD_AUTOSTART_HEARTBEAT:-0}" == "1" ]]; then
  "${RUN_AS[@]}" python -m sellbird run &
  NAME[$!]=heartbeat
  log "heartbeat starting (SELLBIRD_AUTOSTART_HEARTBEAT=1)"
else
  log "heartbeat not started; start it from the dashboard or set SELLBIRD_AUTOSTART_HEARTBEAT=1"
fi

if [[ -n "${BACKUP_S3_BUCKET:-}" ]]; then
  "${RUN_AS[@]}" python "$APP/deploy/railway/backup.py" --loop &
  NAME[$!]=backup
  log "nightly backup loop started"
fi

shutdown() {
  log "stopping"
  kill -TERM "${!NAME[@]}" 2>/dev/null || true
  wait || true
  exit 0
}
trap shutdown TERM INT

# Exit (so Railway restarts us) when the dashboard or Caddy dies. The
# heartbeat and backup loop are logged but don't take the container down:
# the dashboard's Stop ends the heartbeat on purpose, and a crashed one is
# restarted from the dashboard, which must stay reachable to diagnose it.
while ((${#NAME[@]})); do
  set +e
  wait -n -p done_pid "${!NAME[@]}"
  status=$?
  set -e
  name="${NAME[$done_pid]:-?}"
  unset "NAME[$done_pid]"
  case "$name" in
    heartbeat|backup)
      if ((status == 0 || status == 143)); then
        log "$name stopped (exit $status); dashboard keeps running"
      else
        log "ERROR: $name exited with status $status; dashboard keeps running (restart it there)"
      fi
      continue ;;
  esac
  log "$name exited with status $status; stopping the container"
  kill -TERM "${!NAME[@]}" 2>/dev/null || true
  wait || true
  exit $((status == 0 ? 1 : status))
done
