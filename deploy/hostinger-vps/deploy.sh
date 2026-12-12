#!/usr/bin/env bash
# Pull the latest main, install, migrate, build and restart. Run on the VPS as the `tanvi` user:
#   /srv/tanvi/app/deploy/hostinger-vps/deploy.sh
set -euo pipefail

APP_DIR=/srv/tanvi/app
ENV_FILE=/etc/tanvi/tanvi.env

cd "$APP_DIR"
git pull --ff-only origin main

# Load DATABASE_URL etc. for migrate and build (the build reads the env; it never prints values).
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

npm ci --include=dev
npm run generate -w @tanvi/database
npm run db:migrate
npm run build

sudo /usr/bin/systemctl restart tanvi
sleep 3
systemctl is-active --quiet tanvi && echo "Deployed $(git rev-parse --short HEAD); service is running."
