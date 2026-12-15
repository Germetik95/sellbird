// Railway Infrastructure as Code for the ApricotJam Sellbird deployment.
// Preview with `railway config plan`, apply with `railway config apply`.
//
// Secrets are never written here: preserve() keeps whatever was set with
// `railway variables --set` (see DEPLOY_NOTES.md for the full list).
// SQLite + files on one volume: never raise replicas above 1.
import { defineRailway, project, service, github, volume, preserve } from "railway/iac";

const FORK = "Germetik95/sellbird"; // set once the fork exists
const BRANCH = "deploy/railway";

export default defineRailway(() => {
  const data = volume("sellbird-data", { sizeMB: 5120 });

  const sellbird = service("sellbird", {
    source: github(FORK, { branch: BRANCH }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "deploy/railway/Dockerfile",
    },
    healthcheck: "/healthz",
    healthcheckTimeout: 120,
    replicas: 1,
    volumeMounts: { "/data": data },
    env: {
      SELLBIRD_HOME: "/data",
      TZ: preserve(),
      SELLBIRD_AUTOSTART_HEARTBEAT: preserve(),
      // Claude: exactly one of these two.
      CLAUDE_CODE_OAUTH_TOKEN: preserve(),
      ANTHROPIC_API_KEY: preserve(),
      // Front door (Caddy).
      DASHBOARD_BASIC_AUTH_USER: preserve(),
      DASHBOARD_BASIC_AUTH_HASH: preserve(),
      // Email (SMTP + IMAP).
      SMTP_HOST: preserve(), SMTP_PORT: preserve(), SMTP_USERNAME: preserve(), SMTP_PASSWORD: preserve(),
      IMAP_HOST: preserve(), IMAP_PORT: preserve(), IMAP_USERNAME: preserve(), IMAP_PASSWORD: preserve(),
      // Verification.
      REOON_API_KEY: preserve(), ZEROBOUNCE_API_KEY: preserve(), HUNTER_API_KEY: preserve(),
      HUNTER_MONTHLY_SEARCHES: preserve(),
      // Discovery.
      SERPER_API_KEY: preserve(),
      // Backups.
      BACKUP_S3_ENDPOINT: preserve(), BACKUP_S3_BUCKET: preserve(),
      BACKUP_S3_ACCESS_KEY_ID: preserve(), BACKUP_S3_SECRET_ACCESS_KEY: preserve(),
    },
  });

  return project("apricotjam-sellbird", { resources: [sellbird, data] });
});
