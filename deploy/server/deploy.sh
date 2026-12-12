#!/usr/bin/env bash
# Pull the latest main, install, migrate, build and reload PM2. Run on the server as the `tanvi` user:
#   /srv/tanvi/app/deploy/server/deploy.sh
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

pm2 startOrReload deploy/server/ecosystem.config.cjs
pm2 save

# Wait for the app to answer on localhost before calling the deploy good.
for _ in $(seq 1 20); do
  if curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:3000/; then
    echo "Deployed $(git rev-parse --short HEAD); app is answering."
    exit 0
  fi
  sleep 3
done
echo "App did not answer within 60s. Check: pm2 logs tanvi --lines 100" >&2
exit 1
