#!/usr/bin/env bash
# Call one /api/cron/* job on the local app. Used from the `tanvi` user's crontab (docs/DEPLOYMENT.md).
# The secret is passed on stdin, so it never appears in the process list.
set -euo pipefail

job="${1:-}"
case "$job" in
  expire-orders | process-outbox | sweep-tryon) ;;
  *) echo "usage: $0 expire-orders|process-outbox|sweep-tryon" >&2; exit 2 ;;
esac

secret="$(grep -E '^CRON_SECRET=' /etc/tanvi/tanvi.env | head -n1 | cut -d= -f2- | tr -d '"' | tr -d "'")"
if [ -z "$secret" ]; then
  echo "CRON_SECRET is not set in /etc/tanvi/tanvi.env" >&2
  exit 1
fi

curl -fsS -X POST --max-time 120 -o /dev/null \
  --header @- "http://127.0.0.1:3000/api/cron/$job" <<<"Authorization: Bearer $secret"
