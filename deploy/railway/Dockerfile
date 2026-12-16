# Sellbird on Railway. Build context: repo root (see railway.json).
# Based on the upstream Dockerfile; differences:
#  - SELLBIRD_HOME=/data (the Railway volume), defaults shipped in /app/defaults
#  - Caddy in front of the loopback-only dashboard (deploy/railway/Caddyfile)
#  - tini + entrypoint.sh supervise dashboard, Caddy, optional heartbeat/backup
#  - Chromium optional (WITH_CHROMIUM=0 slims the image)
ARG CADDY_VERSION=2.11.9
FROM caddy:${CADDY_VERSION} AS caddy

FROM python:3.12-slim

ARG WITH_CHROMIUM=1

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PLAYWRIGHT_BROWSERS_PATH=/ms-playwright \
    PYTHONPATH=/app \
    SELLBIRD_HOME=/data \
    CLAUDE_CONFIG_DIR=/data/.claude \
    DISABLE_AUTOUPDATER=1

RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates tini util-linux libatomic1 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt boto3 \
    && if [ "$WITH_CHROMIUM" = "1" ]; then playwright install --with-deps chromium; fi \
    && rm -rf /var/lib/apt/lists/* /root/.cache

RUN groupadd --gid 1000 sellbird \
    && useradd --create-home --uid 1000 --gid 1000 sellbird \
    && mkdir -p /ms-playwright /data \
    && chown -R sellbird:sellbird /ms-playwright /data

# Code is root-owned and read-only to the app; everything writable is in /data.
COPY sellbird/ sellbird/
# The dashboard's fetches use credentials:'omit', so the Caddy gate cookie never
# reached /api and every call got the login redirect ("Offline"). Send it
# same-origin; Caddy strips Cookie before the dashboard. Fails the build if
# upstream changes these lines.
RUN test "$(grep -c "'omit'" sellbird/web/auth.js)" = 2 \
    && sed -i "s/'omit'/'same-origin'/" sellbird/web/auth.js
# Defaults the entrypoint copies into /data on first boot (never overwrites).
COPY prompts/ defaults/prompts/
COPY skills/ defaults/skills/
COPY sellbird.yaml .env.example defaults/
COPY deploy/railway/ deploy/railway/
# config.load_env() looks for .env next to the code, not in SELLBIRD_HOME.
RUN ln -s /data/.env /app/.env && chmod +x deploy/railway/entrypoint.sh

# Claude Code CLI: installed with the official installer, then the binary is
# moved to /opt/claude (root-owned, same for every user). /usr/local/bin/claude
# and /usr/local/bin/sellbird are as-sellbird.sh, so `railway ssh` shells work
# as root and still run everything as `sellbird` against /data.
# Claude's config and login live in CLAUDE_CONFIG_DIR=/data/.claude (volume).
RUN installer="$(mktemp)" \
    && curl -fsSL https://claude.ai/install.sh -o "$installer" \
    && HOME=/tmp/claude-install bash "$installer" \
    && mkdir -p /opt/claude/bin \
    && cp "$(readlink -f /tmp/claude-install/.local/bin/claude)" /opt/claude/bin/claude \
    && chmod 755 /opt/claude/bin/claude \
    && rm -rf "$installer" /tmp/claude-install \
    && chmod 755 deploy/railway/as-sellbird.sh \
    && ln -s /app/deploy/railway/as-sellbird.sh /usr/local/bin/claude \
    && ln -s /app/deploy/railway/as-sellbird.sh /usr/local/bin/sellbird

USER sellbird
RUN mkdir -p /tmp/cfg && CLAUDE_CONFIG_DIR=/tmp/cfg claude --version \
    && python -c "from sellbird.claude_runtime import check_cli; print(check_cli())" \
    && rm -rf /tmp/cfg \
    && PORT=8080 DASHBOARD_BASIC_AUTH_USER=build DASHBOARD_BASIC_AUTH_HASH='$2a$14$9Bn6.SEKCklXEZ6qOfmjsewjt2CyD4HJhTWdEyBlQlXbth9JTFSOy' \
       SELLBIRD_GATE_SECRET=00000000000000000000000000000000 SELLBIRD_GATE_MAX_AGE=1 \
       caddy validate --config /app/deploy/railway/Caddyfile --adapter caddyfile

# Root, so the entrypoint can chown the Railway volume; it then drops every
# process to `sellbird`.
USER root

# Railway uses railway.json's healthcheckPath; this is for plain Docker.
HEALTHCHECK --interval=1m --timeout=10s --start-period=1m --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT}/healthz" || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/app/deploy/railway/entrypoint.sh"]
