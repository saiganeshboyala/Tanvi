# Deployment

Target: **one AWS EC2 instance (Ubuntu 24.04) in Mumbai (ap-south-1), with the app run by PM2** (decided 2026-12-12; not launched yet). Everything runs on one machine: Node 22 under PM2, PostgreSQL, Nginx with TLS, and the uploads directory on the instance's EBS disk. Config files are in [`deploy/server/`](../deploy/server/).

Managed hosts with no disk that persists (Vercel, Amplify, App Runner, ECS/Fargate) are not suitable until an S3 upload driver exists. The same steps work on any Ubuntu 24.04 VPS (for example Lightsail or Hostinger KVM).

## Requirements
Node 22+, PostgreSQL 15+, a persistent location for uploaded images, and a trusted reverse proxy (TLS termination) in front of the app that **overwrites** `X-Forwarded-For`.

## Environment
See `.env.example`. On the server these values live in `/etc/tanvi/tanvi.env` (owner `root:tanvi`, mode `640`), never in the repo.
Required: `DATABASE_URL`, `APP_ENCRYPTION_KEY`, `APP_HASH_SECRET`, `SITE_URL` (public origin, no trailing slash), `STORAGE_LOCAL_DIR` (absolute path outside the app directory), `CRON_SECRET` (needed by the cron jobs). Optional: `RAZORPAY_*`, session timeouts, `NEXT_PUBLIC_TRYON_ENABLED` (build-time).
Do not put `NODE_ENV` in this file: the PM2 process file sets it, and `npm ci` would skip build tools if it were set there. Never set `RAZORPAY_API_BASE_URL` in production.

## AWS EC2 + PM2: first-time setup

### 1. Launch the EC2 instance (EC2 console, region **Asia Pacific (Mumbai) ap-south-1**)
- **Launch instance** → AMI **Ubuntu Server 24.04 LTS** (64-bit x86).
- Instance type: **t3.medium** (2 vCPU, 4 GB) is recommended, because `next build` runs on the server. **t3.small** (2 GB) works with the swap file from step 2. The 1 GB free-tier types cannot build the app.
- Key pair: create one and download the `.pem` file (keep it safe; it is the only way in).
- Security group:
  - **SSH 22 from "My IP" only**;
  - **HTTP 80** and **HTTPS 443** from anywhere (IPv4 and IPv6);
  - nothing else. Never open 5432 (PostgreSQL) or 3000 (the app).
- Storage: **30 GB gp3** (uploads and backups live on this disk).
- After launch:
  - **Elastic IP:** allocate one and associate it with the instance, so the IP survives stop/start. AWS bills every public IPv4 address hourly, Elastic or not.
  - **Termination protection:** turn it on (Actions → Instance settings).
  - **Disk backups:** EC2 → **Lifecycle Manager** → create a policy that takes daily EBS snapshots of the volume and keeps 7.
- DNS: point `A` records for `example.com` and `www` to the Elastic IP (at your registrar, or in Route 53).
- Connect with `ssh -i <key>.pem ubuntu@ELASTIC_IP`. You sign in as `ubuntu`; run `sudo -i` for the steps below marked "as root".

### 2. Base packages, firewall, swap (as root)
```bash
apt update && apt -y upgrade
apt -y install git curl nginx postgresql postgresql-contrib certbot python3-certbot-nginx ufw
curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt -y install nodejs   # Node 22, matches .nvmrc
ufw allow OpenSSH && ufw allow 'Nginx Full' && ufw --force enable   # second layer behind the security group
npm install -g pm2
# 2 GB swap so the build can't run out of memory (required on t3.small, harmless on t3.medium)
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
Values containing `&`, spaces or `$` must be in double quotes, because this file is also loaded by the shell. Generate each secret on the server and paste it in (`openssl rand -base64 32` for `APP_ENCRYPTION_KEY`; `openssl rand -base64 48` for `APP_HASH_SECRET` and `CRON_SECRET`):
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

### 4b. Using Amazon RDS instead of PostgreSQL on the instance (current production setup)
Production uses RDS PostgreSQL 18 (`database-2`, ap-south-1, database `tanvi`). Skip the database lines of step 3 (and the `postgresql` package in step 2) and do this instead:
- **RDS security group:** allow inbound **PostgreSQL 5432 only from the EC2 instance's security group** (not 0.0.0.0/0). Set *Publicly accessible* to **No**. RDS and EC2 must be in the same VPC.
- **RDS backups:** check automated backups are on (retention 7 days or more).
- **On the instance (as root):**
  - Install `psql`/`pg_dump` 18 from the PostgreSQL apt repo. It must match the server's major version or `backup.sh` fails.
  - Download the RDS CA bundle. RDS forces TLS, and Node does not trust Amazon's CA by default.
  - Create a dedicated app role instead of using the master user.
```bash
apt -y install postgresql-common && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh && apt -y install postgresql-client-18
curl -fsSL -o /etc/tanvi/rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem && chmod 644 /etc/tanvi/rds-ca.pem
RDS_HOST=database-2.c7e6gsm8sl7x.ap-south-1.rds.amazonaws.com
APP_DB_PASS="$(openssl rand -hex 24)"
psql "host=$RDS_HOST port=5432 dbname=tanvi user=postgres sslmode=verify-full sslrootcert=/etc/tanvi/rds-ca.pem" -v pw="$APP_DB_PASS" <<'SQL'
CREATE ROLE tanvi LOGIN PASSWORD :'pw';
GRANT tanvi TO postgres;
ALTER DATABASE tanvi OWNER TO tanvi;
SQL
```
- `DATABASE_URL` in `/etc/tanvi/tanvi.env` is then:
  `DATABASE_URL="postgresql://tanvi:<APP_DB_PASS>@<RDS_HOST>:5432/tanvi?sslmode=require&sslrootcert=/etc/tanvi/rds-ca.pem"`
  **Keep the double quotes.** The file is loaded with `. /etc/tanvi/tanvi.env` by `deploy.sh`, `backup.sh` and the manual steps. Unquoted, the shell treats `&` as "run in background": `DATABASE_URL` stays unset and the shell prints the full URL, password included.
  The app's driver verifies the certificate against that bundle. Prisma's migrate engine ignores `sslrootcert`, but still connects over TLS.

### 5. Get the code (as `tanvi`)
The GitHub repo is private, so give the server a read-only **deploy key**:
```bash
sudo -iu tanvi
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 && cat ~/.ssh/id_ed25519.pub
# GitHub → repo → Settings → Deploy keys → Add (leave "write access" off)
git clone git@github.com:saiganeshboyala/Tanvi.git /srv/tanvi/app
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

### 8. Start the app with PM2
As `tanvi`:
```bash
sudo -iu tanvi
pm2 start /srv/tanvi/app/deploy/server/ecosystem.config.cjs
pm2 save                     # remember the process list for reboots
pm2 install pm2-logrotate    # stop logs filling the disk
curl -fsS -o /dev/null http://127.0.0.1:3000/ && echo "app is answering"
exit                         # back to root
```
As root, make PM2 start on boot (this creates a `pm2-tanvi` systemd unit):
```bash
env PATH="$PATH:/usr/bin" pm2 startup systemd -u tanvi --hp /srv/tanvi
```
[`ecosystem.config.cjs`](../deploy/server/ecosystem.config.cjs) runs one Next.js process on 127.0.0.1:3000 and loads secrets with Node's `--env-file`, so PM2 never copies them into its dump file. Check it with `pm2 status`, `pm2 logs tanvi --lines 100`. Reboot once (`reboot`) and confirm the site comes back by itself.

### 9. Nginx and HTTPS (as root)
```bash
cp /srv/tanvi/app/deploy/server/nginx-tanvi.conf /etc/nginx/sites-available/tanvi
sed -i 's/example\.com/YOURDOMAIN.com/g' /etc/nginx/sites-available/tanvi
ln -s /etc/nginx/sites-available/tanvi /etc/nginx/sites-enabled/tanvi && rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx
certbot --nginx -d YOURDOMAIN.com -d www.YOURDOMAIN.com --redirect   # free Let's Encrypt cert, auto-renews
```
### 10. Cron jobs and backups (as `tanvi`: `crontab -e`)
```cron
*/5  * * * * /srv/tanvi/app/deploy/server/cron.sh expire-orders
*/5  * * * * /srv/tanvi/app/deploy/server/cron.sh process-outbox
*/15 * * * * /srv/tanvi/app/deploy/server/cron.sh sweep-tryon
30 2 * * *   /srv/tanvi/app/deploy/server/backup.sh >> /var/backups/tanvi/backup.log 2>&1
```

### 11. Razorpay (only when keys exist)
Add `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET` and `RAZORPAY_WEBHOOK_SECRET` to `/etc/tanvi/tanvi.env`, run `pm2 restart tanvi` as `tanvi` (Node re-reads the file on restart), then set up the webhook as described in INTEGRATIONS.md. Payments are unverified until a real test-mode payment has passed.

## Later deploys
```bash
ssh -i <key>.pem ubuntu@ELASTIC_IP
sudo -iu tanvi /srv/tanvi/app/deploy/server/deploy.sh
```
It pulls `main`, installs, applies migrations, builds, reloads PM2, and waits until the app answers on localhost. The site is unavailable for a few seconds during the reload. If the build fails, the old process keeps serving, because the reload only runs after a successful build. Changing a `NEXT_PUBLIC_*` value needs a rebuild (run `deploy.sh`), not just a restart.

## Known blockers for production
- **Image storage is local disk**, so the app is limited to one server. Running more than one server needs an S3-compatible driver (not written; provider not chosen).
- CSP allows inline scripts (tighten to nonces).
- Razorpay integration unverified with live/test credentials.
- Not yet deployed. None of the steps above has been run against a real EC2 instance.

## Backups
`backup.sh` writes a nightly `pg_dump` and an uploads tarball to `/var/backups/tanvi` and keeps them for 14 days. **This copy is on the same server.** The EBS snapshots from step 1 cover the whole disk. Still copy the files off the instance (an S3 bucket is the natural choice on AWS) (the destination is not chosen yet, see OPEN_QUESTIONS).
Restore drill: `createdb` a scratch DB, run `pg_restore --no-owner -d <scratch> db-*.dump`, run `npm run db:migrate` against it (no-op if current), start the app against it, and check an order and an image. Not yet exercised.
