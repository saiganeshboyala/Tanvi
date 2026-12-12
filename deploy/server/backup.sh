#!/usr/bin/env bash
# Nightly backup of the database and the uploads directory to /var/backups/tanvi, keeping 14 days.
# Run as the `tanvi` user from cron. This copy is ON the same server: also copy it off-server
# (see docs/DEPLOYMENT.md), or a lost VPS loses the backups too.
set -euo pipefail

ENV_FILE=/etc/tanvi/tanvi.env
DEST=/var/backups/tanvi
KEEP_DAYS=14

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

# The query string is dropped below, so carry the TLS settings (needed for Amazon RDS) via libpq env vars.
# pg_dump must be the same major version as the server or newer (RDS PostgreSQL 18 -> postgresql-client-18).
case "$DATABASE_URL" in
  *sslrootcert=*)
    PGSSLROOTCERT="$(sed -n 's/.*sslrootcert=\([^&]*\).*/\1/p' <<<"$DATABASE_URL")"
    export PGSSLMODE=verify-full PGSSLROOTCERT
    ;;
esac

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
umask 077
mkdir -p "$DEST"

# pg_dump rejects Prisma-only query parameters such as ?schema=, so drop the query string.
pg_dump --format=custom --no-owner --file="$DEST/db-$stamp.dump" "${DATABASE_URL%%\?*}"
tar -czf "$DEST/uploads-$stamp.tar.gz" -C "$(dirname "$STORAGE_LOCAL_DIR")" "$(basename "$STORAGE_LOCAL_DIR")"

find "$DEST" -type f \( -name 'db-*.dump' -o -name 'uploads-*.tar.gz' \) -mtime +"$KEEP_DAYS" -delete
echo "Backup $stamp written to $DEST"
