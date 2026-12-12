# Deployment

Target: **AWS Lightsail, one Ubuntu instance in Mumbai (ap-south-1)** (decided 2026-12-12; not created yet). Everything runs on one machine: Node 22, PostgreSQL, Nginx with TLS, and the uploads directory on local disk. Config files are in [`deploy/server/`](../deploy/server/).

Managed hosts with no disk that persists (Vercel, Amplify, App Runner, ECS/Fargate) are not suitable until an S3 upload driver exists. The same steps work on any Ubuntu 24.04 VPS (for example EC2 or Hostinger KVM).

## Requirements
Node 22+, PostgreSQL 15+, a persistent location for uploaded images, and a trusted reverse proxy (TLS termination) in front of the app that **overwrites** `X-Forwarded-For`.

## Environment
See `.env.example`. On the server these values live in `/etc/tanvi/tanvi.env` (owner `root:tanvi`, mode `640`), never in the repo.
Required: `DATABASE_URL`, `APP_ENCRYPTION_KEY`, `APP_HASH_SECRET`, `SITE_URL` (public origin, no trailing slash), `STORAGE_LOCAL_DIR` (absolute path outside the app directory), `CRON_SECRET` (needed by the cron jobs). Optional: `RAZORPAY_*`, session timeouts, `NEXT_PUBLIC_TRYON_ENABLED` (build-time).
Do not put `NODE_ENV` in this file: the systemd unit sets it, and `npm ci` would skip build tools if it were set there. Never set `RAZORPAY_API_BASE_URL` in production.

## AWS Lightsail: first-time setup

### 1. Create the instance (Lightsail console)
- **Create instance** → Region **Mumbai (ap-south-1)** → Platform **Linux/Unix** → **OS Only** → **Ubuntu 24.04 LTS**.
- Plan: **4 GB RAM** is recommended, because `next build` runs on the server. **2 GB** works with the swap file from step 2. Smaller plans cannot build the app.
- SSH key: use the default key for the region, or upload your own public key.
- **Networking tab:**
  - **Static IP:** create one and attach it to the instance. It is free while attached; without it the IP changes when the instance stops.
  - **IPv4 firewall:** keep SSH (22) and HTTP (80), and add **HTTPS (443)**. Do the same on the IPv6 firewall if IPv6 is on.
  - Never open 5432 (PostgreSQL) or 3000 (the app).
- **Snapshots tab:** turn on **automatic snapshots** (daily). They are billed per GB stored.
- DNS: point `A` records for `example.com` and `www` to the static IP (at your registrar, or with a Lightsail DNS zone).
- Connect with the browser SSH button, or `ssh -i <key>.pem ubuntu@STATIC_IP`. You sign in as `ubuntu`; run `sudo -i` for the steps below marked "as root".

### 2. Base packages, firewall, swap (as root)
```bash
apt update && apt -y upgrade
apt -y install git curl nginx postgresql postgresql-contrib certbot python3-certbot-nginx ufw
curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt -y install nodejs   # Node 22, matches .nvmrc
ufw allow OpenSSH && ufw allow 'Nginx Full' && ufw --force enable
# 2 GB swap so the build can't run out of memory (required on the 2 GB plan, harmless on 4 GB) so the build doesn't run out of memory
fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab
```
PostgreSQL on Ubuntu listens on localhost only by default. Keep it that way, and do not open port 5432.

### 3. App user, directories, database (as root)
```bash
useradd --system --create-home --home-dir /srv/tanvi --shell /bin/bash tanvi
mkdir -p /var/lib/tanvi/uploads /var/backups/tanvi /etc/tanvi
chown -R tanvi:tanvi /var/lib/tanvi /var/backups/tanvi && chmod 700 /var/lib/tanvi/uploads /var/backups/tanvi

DB_PASS="$(openssl rand -hex 24)"                       # hex: no characters that need URL-escaping
sudo -u postgres psql -c "CREATE ROLE tanvi LOGIN PASSWORD '$DB_PASS';"
sudo -u postgres psql -c "CREATE DATABASE tanvi OWNER tanvi;"
echo "$DB_PASS"                                          # paste into DATABASE_URL below, then clear your scrollback
```

### 4. Secrets file (as root)
Generate each secret on the server and paste it in (`openssl rand -base64 32` for `APP_ENCRYPTION_KEY`; `openssl rand -base64 48` for `APP_HASH_SECRET` and `CRON_SECRET`):
```bash
cat > /etc/tanvi/tanvi.env <<'EOF'
DATABASE_URL=postgresql://tanvi:PASTE_DB_PASS@127.0.0.1:5432/tanvi
APP_ENCRYPTION_KEY=PASTE
APP_HASH_SECRET=PASTE
CRON_SECRET=PASTE
SITE_URL=https://example.com
STORAGE_LOCAL_DIR=/var/lib/tanvi/uploads
EOF
chown root:tanvi /etc/tanvi/tanvi.env && chmod 640 /etc/tanvi/tanvi.env
```
**Back up `APP_ENCRYPTION_KEY` somewhere safe off the server** (e.g. a password manager). If you lose it, every admin's MFA enrolment becomes unreadable.

### 5. Get the code (as `tanvi`)
The GitHub repo is private, so give the server a read-only **deploy key**:
```bash
sudo -iu tanvi
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 && cat ~/.ssh/id_ed25519.pub
# GitHub → repo → Settings → Deploy keys → Add (leave "write access" off)
git clone git@github.com:revotron8753/Tanvi.git /srv/tanvi/app
chmod +x /srv/tanvi/app/deploy/server/*.sh
```

### 6. Install, migrate, seed, build (as `tanvi`)
```bash
cd /srv/tanvi/app
set -a; . /etc/tanvi/tanvi.env; set +a
npm ci --include=dev
npm run generate -w @tanvi/database
npm run db:migrate          # applies SQL migrations; never `prisma db push`
npm run db:seed             # idempotent: categories, roles, location
npm run build
```

### 7. First Super Admin (as `tanvi`, same shell)
```bash
read -rp "Email: " BOOTSTRAP_ADMIN_EMAIL; read -rp "Name: " BOOTSTRAP_ADMIN_NAME; read -rsp "Password: " BOOTSTRAP_ADMIN_PASSWORD; echo
export BOOTSTRAP_ADMIN_EMAIL BOOTSTRAP_ADMIN_NAME BOOTSTRAP_ADMIN_PASSWORD
npm run create-super-admin -w @tanvi/web
unset BOOTSTRAP_ADMIN_EMAIL BOOTSTRAP_ADMIN_NAME BOOTSTRAP_ADMIN_PASSWORD
exit                        # back to root
```
Reading the password with `read -s` keeps it out of the shell history. Sign in and enrol MFA straight after the first deploy.

### 8. Service, Nginx, HTTPS (as root)
```bash
cp /srv/tanvi/app/deploy/server/tanvi.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now tanvi
echo 'tanvi ALL=(root) NOPASSWD: /usr/bin/systemctl restart tanvi' > /etc/sudoers.d/tanvi && chmod 440 /etc/sudoers.d/tanvi

cp /srv/tanvi/app/deploy/server/nginx-tanvi.conf /etc/nginx/sites-available/tanvi
sed -i 's/example\.com/YOURDOMAIN.com/g' /etc/nginx/sites-available/tanvi
ln -s /etc/nginx/sites-available/tanvi /etc/nginx/sites-enabled/tanvi && rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx
certbot --nginx -d YOURDOMAIN.com -d www.YOURDOMAIN.com --redirect   # free Let's Encrypt cert, auto-renews
```
Check the app with `systemctl status tanvi` and `journalctl -u tanvi -n 100`.

### 9. Cron jobs and backups (as `tanvi`: `crontab -e`)
```cron
*/5  * * * * /srv/tanvi/app/deploy/server/cron.sh expire-orders
*/5  * * * * /srv/tanvi/app/deploy/server/cron.sh process-outbox
*/15 * * * * /srv/tanvi/app/deploy/server/cron.sh sweep-tryon
30 2 * * *   /srv/tanvi/app/deploy/server/backup.sh >> /var/backups/tanvi/backup.log 2>&1
```

### 10. Razorpay (only when keys exist)
Add `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET` and `RAZORPAY_WEBHOOK_SECRET` to `/etc/tanvi/tanvi.env`, run `systemctl restart tanvi`, then set up the webhook as described in INTEGRATIONS.md. Payments are unverified until a real test-mode payment has passed.

## Later deploys
```bash
ssh -i <key>.pem ubuntu@STATIC_IP
sudo -iu tanvi /srv/tanvi/app/deploy/server/deploy.sh
```
It pulls `main`, installs, applies migrations, builds and restarts. The site is unavailable for a few seconds during the restart. If the build fails, the old process keeps serving, because the restart only runs after a successful build.

## Known blockers for production
- **Image storage is local disk**, so the app is limited to one server. Running more than one server needs an S3-compatible driver (not written; provider not chosen).
- CSP allows inline scripts (tighten to nonces).
- Razorpay integration unverified with live/test credentials.
- Not yet deployed. None of the steps above has been run against a real Lightsail instance.

## Backups
`backup.sh` writes a nightly `pg_dump` and an uploads tarball to `/var/backups/tanvi` and keeps them for 14 days. **This copy is on the same server.** Lightsail's automatic snapshots (step 1) cover the whole disk. Still copy the files off-server (the destination is not chosen yet, see OPEN_QUESTIONS).
Restore drill: `createdb` a scratch DB, run `pg_restore --no-owner -d <scratch> db-*.dump`, run `npm run db:migrate` against it (no-op if current), start the app against it, and check an order and an image. Not yet exercised.
