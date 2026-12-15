# Deploy notes: Sellbird on Railway (fork)

This fork adds a Railway deploy layer on top of upstream Sellbird. It doesn't change
any upstream file, so `git merge upstream/main` should stay conflict-free.

## Architecture

```
Internet ─HTTPS─▶ Railway edge ─▶ $PORT : Caddy
                                   │  /healthz            → 200, no auth (Railway healthcheck)
                                   │  /__gate/login       → basic auth → sets sb_gate cookie
                                   │  everything else     → needs sb_gate cookie, else 302 to login
                                   │  rewrites Host → 127.0.0.1:5555, Origin → http://127.0.0.1:5555
                                   │  (Origin only when it is our own https origin), drops Cookie
                                   ▼
                     127.0.0.1:5555 : sellbird dashboard (upstream, loopback-only, Bearer token)
Volume /data ◀── SELLBIRD_HOME=/data
```

**Why a cookie and not plain basic auth.** The dashboard's `web/auth.js` sends its token as
`Authorization: Bearer …` on every API call. Basic auth reads that same header, so basic auth
would only protect the first page load. Instead, basic auth protects one path, which sets a
`Secure; HttpOnly; SameSite=Strict` cookie, and Caddy checks for that cookie on everything else.
There are two layers: you sign in at the gate, then the dashboard token unlocks the app.

What we tested locally (upstream dashboard + Caddy 2.11.9):
- No cookie, or a wrong one, gets a 302 to the login page. That includes requests that carry a valid Bearer token.
- With the cookie but no Bearer token, the dashboard answers 401.
- With the cookie and a Bearer token, GET and POST work from our own origin.
- A foreign Origin gets a 403 from the dashboard's own check.
- Start and Stop for the heartbeat work through the proxy.

Card clicks (`/api/navigate/card`) are refused behind the proxy. Cards come from a local
agent, so this loses nothing on Railway.

## Files (all new)

| File | Purpose |
|---|---|
| `deploy/railway/Dockerfile` | Image: Python 3.12, Caddy (from `caddy:2.11.9`), tini, Claude CLI, optional Chromium (`WITH_CHROMIUM=0` drops it) |
| `deploy/railway/Dockerfile.dockerignore` | Build-context allowlist for this Dockerfile. The root `.dockerignore` stays upstream's |
| `deploy/railway/entrypoint.sh` | Checks env, fixes volume ownership, seeds `/data`, starts dashboard → Caddy → optional heartbeat and backup |
| `deploy/railway/Caddyfile` | The front door described above |
| `deploy/railway/backup.py` | Nightly SQLite online backup + tar of `/data` → S3/R2 |
| `deploy/railway/.env.railway.example` | Every variable, grouped, empty |
| `.railway/railway.ts` | Railway Infrastructure as Code (replaces `railway.json`, which Railway stops reading on 2027-01-01) |
| `DEPLOY_NOTES.md` | This file |

**Upstream files touched: none.**

## Behaviour worth knowing

- **Root then drop.** The container starts as root only to `chown` the Railway volume, which
  Railway mounts as root. Every process then runs as `sellbird` via `setpriv`. We chose this
  over running as root (`RAILWAY_RUN_UID=0` isn't needed) because the app, the Claude CLI and
  Caddy never hold root.
- **Seeding.** On first boot the entrypoint copies `sellbird.yaml`, `.env.example`, `prompts/*.md`
  and `skills/*.md` into `/data` if they're missing. It never overwrites. New prompts or skills from
  upstream are copied on the next boot. Changes upstream makes to files you already have are *not*
  copied, the same as upstream's own `seed_home`.
- **`.env`.** Upstream's `config.load_env()` looks for `.env` next to the code, not in
  `SELLBIRD_HOME`. The image links `/app/.env` to `/data/.env` to fix that. Railway variables always
  win over `.env`: every load uses `override=False`, except right after you save a key in the
  dashboard. Keep secrets in Railway variables. Use `/data/.env` only for keys the dashboard writes.
- **Heartbeat.** It doesn't resume on its own upstream. With `SELLBIRD_AUTOSTART_HEARTBEAT=1` the
  entrypoint starts `sellbird run` next to the dashboard. If Sellbird isn't set up yet, it skips
  this and logs a warning. Stop and Start in the dashboard still work. When the heartbeat exits,
  whether stopped or crashed, the entrypoint logs it and keeps the container up so you can
  restart it from the dashboard. If the dashboard or Caddy exits, the container exits and
  Railway restarts it.
- **Claude usage gate.** The "% of plan used" gate only reads `~/.claude` credentials, so with
  `CLAUDE_CODE_OAUTH_TOKEN` it can't see the quota and falls back to `usage.max_daily_calls`.
  Set that number on purpose.
- **Timezone.** Send windows use `usage.quiet_hours.timezone` in the YAML, plus each
  recipient's own zone. `TZ` only changes log timestamps.
- **Unlock link in logs.** The dashboard prints its unlock link (with the token) at start, so
  anyone with access to the Railway project can read it in the logs. To rotate the token, delete
  `/data/data/dashboard-token` and redeploy.
- **Single replica, always.** SQLite and local files mean more than one replica would corrupt state.

## Railway setup

```bash
railway login
railway init --name apricotjam-sellbird          # environment: production
railway add --service sellbird                    # or link the GitHub fork in the UI
railway volume add --mount-path /data             # then resize to 5 GB in the UI
railway variables --set "SELLBIRD_HOME=/data" --set "SELLBIRD_AUTOSTART_HEARTBEAT=0"
# secrets: one --set per variable, typed by you, never echoed (see .env.railway.example)
railway domain                                    # generates *.up.railway.app
railway up                                        # or deploy from the fork's deploy/railway branch
railway logs
```

Or, once the fork exists, set `FORK` in `.railway/railway.ts` and run
`railway config plan`, then `railway config apply`.

## First run

1. Deploy with `SELLBIRD_AUTOSTART_HEARTBEAT=0`.
2. Open `https://<domain>/__gate/login` and sign in with the basic-auth user.
3. Find the line `Open this link to unlock it` in the Railway logs. Open the same link with
   `http://127.0.0.1:5555` replaced by `https://<domain>`.
4. `railway ssh`. Then `su sellbird -s /bin/bash`, `cd /data`, `python -m sellbird setup`, and
   `python -m sellbird train <product-url>`. That writes `/data/sellbird.local.yaml` and
   `/data/skills/…`. Confirm signals in the dashboard.
5. Set up the email provider. For SMTP, test from the dashboard. For Gmail or M365, run
   `sellbird gmail auth` / `sellbird microsoft auth` on a laptop, then copy the token file to
   `/data/data/` and `chown sellbird` it.
6. Dry run: discover a small batch, verify, draft. Confirm that everything waits in the Outbox
   (approval is on by default).
7. `railway variables --set SELLBIRD_AUTOSTART_HEARTBEAT=1`, redeploy, and check the logs for
   `heartbeat starting`.

## Backups

If `BACKUP_S3_BUCKET` is set, the entrypoint runs `backup.py --loop`. Every day at
`BACKUP_HOUR_UTC` it takes a consistent SQLite copy, tars `/data` (without logs and the live db),
and uploads it to `s3://$BACKUP_S3_BUCKET/$BACKUP_S3_PREFIX`. Use a **private** bucket, because
the archive holds `.env` and mailbox tokens. Set retention with a lifecycle rule on the bucket.
To run one now: `railway ssh` → `python /app/deploy/railway/backup.py`.

Restore: stop the service, then unpack the archive's `data-root/` into `/data` (`railway ssh`,
or a one-off service that mounts the volume), then redeploy.

## Merging upstream

```bash
git fetch upstream && git merge upstream/main
pytest -q
```

Then check the following, because the deploy layer relies on them:
- The upstream `Dockerfile`, for new system deps or a changed CLI install. Mirror those changes in ours.
- `requirements.txt`. Picked up automatically.
- `dashboard_auth.py`. Host/Origin/Sec-Fetch rules (the Caddy rewrite depends on them).
- `web/auth.js`. Still Bearer-only, no cookies.
- `home.SEED_GLOBS`, `config.load_env()`, `main._needs_setup()`.
