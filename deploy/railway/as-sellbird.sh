#!/usr/bin/env bash
# `sellbird` and `claude` for an operator shell (railway ssh lands as root in
# /app, often without the service's variables or the image's PATH).
# Installed as /usr/local/bin/sellbird and /usr/local/bin/claude; dispatches on
# the name it was called by. Always runs as the `sellbird` user against /data,
# so files it writes stay owned by the app and Claude's login lands in
# $CLAUDE_CONFIG_DIR on the volume.
set -euo pipefail

# Railway variables, taken from the container's main process when this shell
# lacks them. Read into the environment only; never printed or written.
if [[ "$(id -u)" == "0" && -r /proc/1/environ ]]; then
  while IFS= read -r -d '' kv; do
    k="${kv%%=*}"
    [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    case "$k" in PATH|HOME|PWD|OLDPWD|SHLVL|_) continue ;; esac
    [[ -n "${!k+x}" ]] || export "$kv"
  done < <(cat /proc/1/environ 2>/dev/null || true)
fi

export SELLBIRD_HOME="${SELLBIRD_HOME:-/data}"
export CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-/data/.claude}"
export PYTHONPATH=/app
export HOME=/home/sellbird
export PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin

case "$(basename "$0")" in
  claude)   cmd=(/opt/claude/bin/claude "$@") ;;
  sellbird) cmd=(python -m sellbird "$@"); cd "$SELLBIRD_HOME" ;;
  *) echo "as-sellbird.sh: call me as 'sellbird' or 'claude'" >&2; exit 64 ;;
esac

if [[ "$(id -u)" == "0" ]]; then
  exec setpriv --reuid=sellbird --regid=sellbird --init-groups "${cmd[@]}"
fi
exec "${cmd[@]}"
