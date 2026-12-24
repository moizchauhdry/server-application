#!/usr/bin/env bash
# Backs up the Cattr database, the screenshots/attachments volume and deploy/.env (APP_KEY and other
# secrets) into BACKUP_DIR (default /var/backups/cattr), keeping the newest KEEP (default 7) backups.
#
#   bash deploy/backup.sh
#
# Daily at 03:00 (root crontab, `crontab -e`):
#   0 3 * * * bash /opt/cattr/deploy/backup.sh >> /var/log/cattr-backup.log 2>&1
#
# Copy the backups off the server too (another server, object storage, your computer): a backup on the
# same disk does not survive losing the server.
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/cattr}"
KEEP="${KEEP:-7}"
STAMP="$(date +%Y%m%d-%H%M%S)"
TARGET="$BACKUP_DIR/$STAMP"

cd "$DEPLOY_DIR"
umask 077
mkdir -p "$TARGET"

echo "$(date '+%Y-%m-%dT%H:%M:%S%z') backup to $TARGET"

# Consistent InnoDB dump without locking the tables.
docker compose exec -T db sh -c \
    'exec mysqldump -u root --password="$MYSQL_ROOT_PASSWORD" --single-transaction --quick --routines --triggers --no-tablespaces "$MYSQL_DATABASE"' \
    | gzip > "$TARGET/database.sql.gz"

# Screenshots, attachments and other files from the app's storage volume (read-only mount; the Cattr
# image has no tar).
docker run --rm -v "$(docker compose ps -q app | xargs docker inspect -f '{{range .Mounts}}{{if eq .Destination "/opt/cattr/app/storage"}}{{.Name}}{{end}}{{end}}'):/storage:ro" \
    docker.io/library/alpine:3.25 tar -C /storage -czf - app > "$TARGET/storage.tar.gz"

cp -p .env "$TARGET/env"

echo "$(date '+%Y-%m-%dT%H:%M:%S%z') done: $(du -sh "$TARGET" | cut -f1)"

# Keep only the newest $KEEP backups.
ls -1dt "$BACKUP_DIR"/*/ 2>/dev/null | tail -n +"$((KEEP + 1))" | xargs -r rm -rf
