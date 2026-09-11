# Deploying Haus of Wellness (Go API + Next.js)

Interactive, menu-driven deploy for the Haus of Wellness platform on the **shared**
DigitalOcean droplet `204.48.30.58` (same host as the Haus of Tech marketing landing page).

**Build happens on your machine only.** The server never compiles Go or Next.js and
never runs `docker compose up --build`. Local flow: compile → Docker image build →
`docker save` → SCP → `docker load` → migrate → optional seed → `up -d --no-build`.

## Quick start

**Use WSL (Ubuntu), not Git Bash**, for builds. Git Bash breaks Go paths and usually
has no `rsync`. From PowerShell/CMD:

```bash
wsl
cd /mnt/c/dev/barber-house-charm2
./deploy.sh
```

If you start `./deploy.sh` from Git Bash, it auto-re-launches under WSL.

| Option | What it does |
|--------|----------------|
| 1 | Full deploy: local build → commit/push → server pull → checks → load images → migrate → up |
| 2 | Local build + push to GitHub only |
| 3 | Server pull + load images + migrate + `up -d --no-build` |
| 4 | Restart containers only |
| 5 | Pre-flight checks (ports / DNS / SSL / Docker / Nginx) |
| 6 | **Provision** (idempotent; own dir/nginx/port; skips system pkgs if present) |
| 7 | Tail `deploy.log` |
| 8 | **Manual** image rollback (DB is **not** reverted — confirmed only) |
| 0 | Exit |

On a fresh shared server (landing already provisioned), run **6** once, then **1**.

## Architecture

```
Local:
  go build (linux/amd64) → apps/api/prebuilt-api.tar.gz
  next build (standalone) → apps/web/prebuilt-next.tar.gz
  docker compose build api web → haus-wellness-{api,web}:deploy
  docker save → deploy/artifacts/*.tar

Server:
  git pull (compose + migrations)
  docker load artifacts
  compose up postgres/redis/minio
  compose run --rm migrate
  (optional) seed with APP_ENV=local override — demo only
  compose up -d --no-build api worker web

Internet → host Nginx (:80/:443)
  wellness.hauseoftech.com     → 127.0.0.1:3081 (web)
  api.wellness.hauseoftech.com → 127.0.0.1:8081 (api)
```

In-compose **Caddy is disabled** on this shared host (`compose.shared.yml` puts it
behind profile `caddy`) so it cannot fight the landing page for ports 80/443.

## This server — claimed resources

| Resource | Wellness | Landing (do not touch) |
|----------|----------|-------------------------|
| Host | `204.48.30.58` | same |
| Remote dir | `/opt/haus-of-wellness` | `/opt/haus-of-tech-landing` |
| Compose project | `haus-wellness` | `haus-of-tech` |
| Nginx site | `wellness` | `hauseoftech` |
| Web port | `127.0.0.1:3081` | `127.0.0.1:3080` |
| API port | `127.0.0.1:8081` | — |
| Postgres | `127.0.0.1:15432` | — |
| Redis | `127.0.0.1:16379` | — |
| MinIO | `127.0.0.1:19000/19001` | — |
| Domains / certs | `wellness.hauseoftech.com`, `api.wellness.hauseoftech.com` | `hauseoftech.com` |
| Compose files | `compose.yml` + `compose.prod.yml` + `compose.shared.yml` | landing compose |

After **every** deploy the script checks that the landing page is still reachable
(`DEPLOY_NEIGHBOR_INTERNAL=http://127.0.0.1:3080/` and `DEPLOY_NEIGHBOR_URL`).

## Required environment variables

**One file for API + web:** repo-root `.env` (from `.env.example`).

Compose reads `infra/docker/.env` (deploy copies the root file there). Both
`api` / `worker` / `migrate` and `web` use `env_file: .env` — no secrets in
compose YAML.

During deploy you choose:

1. **Copy** local repo-root `.env` → server  
2. **Edit** server `.env` in nano over SSH  
3. **Seed** from `.env.example` then edit  
4. **Keep** existing server `.env`

**Required keys:** `POSTGRES_PASSWORD`, `JWT_ACCESS_SECRET`, `JWT_REFRESH_SECRET`,
`S3_SECRET_KEY`, plus `DATABASE_URL` / `POSTGRES_*` / `NEXT_PUBLIC_API_URL` / `API_URL`.

Local setup:

```bash
cp .env.example .env
# edit secrets
cp .env infra/docker/.env   # or let ./deploy.sh sync it
```

## Migrations and seed

1. **Migrate** runs on every deploy (`compose run --rm migrate`) after Postgres is healthy.
2. **Seed** is **opt-in** (prompt, default No). The seed binary **refuses** `APP_ENV=production`;
   when you confirm, the script runs a one-shot with `APP_ENV=local` for demo data only.
   Prefer seeding once on a fresh DB, not on every release.

## Rollback safety (read this)

Schema migrations move **forward**. Restoring an older app image after a successful
migrate can break the API if the schema changed.

**Automatic snapshot:** before every image load, the script tags the current
`:deploy` images as `:previous` (and a dated `:pre-YYYYMMDD-HHMMSS`).

**On failure:** if transfer / migrate / compose up / health fails, you are prompted
to roll back to `:previous` (images only — DB is not undone).

**Menu 8:** roll back anytime to `:previous` or a custom `:pre-*` tag.

**Prune:** after a successful local image build, dangling images + builder cache
are pruned. After a successful server bring-up, the server is pruned while
keeping `:deploy`, `:previous`, and the newest few `:pre-*` tags.

- Reachability / up failures never silently mutate the DB.
- Database `migrate down` remains a separate, hand-run ops action.

## Private GitHub repos

When the repo is private, the script asks for a **GitHub PAT** (hidden input). It uses
HTTPS clone/pull with `x-access-token` for that run only and **does not** save the token
to `deploy.config`.

```bash
export DEPLOY_GITHUB_TOKEN=ghp_...
./deploy.sh
```

## `deploy.config`

Created/updated locally. **Gitignored.** Reset by deleting it and re-running `./deploy.sh`.

## Logs & audit

Each run appends to `deploy.log` (gitignored) and prints a change summary labeled
**Haus of Wellness**.

## DNS / SSL note

Until `wellness.hauseoftech.com` and `api.wellness.hauseoftech.com` point at
`204.48.30.58`, DNS checks show a mismatch and certbot will fail — expected and
non-blocking. Success before DNS cutover: containers answer on `127.0.0.1:3081` /
`:8081`, and `nginx -t` passes with the `wellness` site enabled.

## SSH

Authorize your public key on the droplet before first run. Preferred key path is
whatever you set in `deploy.config` (`DEPLOY_SSH_KEY`). On Windows/WSL, copy the key
into the Linux home and `chmod 600` it — OpenSSH rejects world-readable keys under `/mnt/c`.

## Relation to older scripts

`scripts/release-local.sh` + `scripts/deploy-server.sh` remain for the previous
tarball-via-git workflow. Prefer `./deploy.sh` for this shared-server Wellness setup
(image transfer + host Nginx + neighbor checks).

## Manual one-offs

Anything done by hand on the server that the script does not encode should be listed below.

---

## Server notes

- Droplet: `204.48.30.58` — shared with Haus of Tech landing.
- Wellness must never reuse landing’s compose project, nginx site name, or port 3080.
