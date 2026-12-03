#!/usr/bin/env bash
#
# Nightly MeshTexas backup on quigon (replaces the VPS's backup-and-update.sh;
# updates are done by hand with the sync procedure, not on a timer).
#
# Writes one folder per run to $BACKUP_ROOT/<YYYY-MM-DD_HHMM>/:
#   corescope-meshcore.db.zst   consistent SQLite copy (sqlite3 .backup), quick_check'd
#   corescope-users.db.zst      same, integrity_check'd (accounts: keep private)
#   broker-abuse-detection.db   same, from broker/data
#   config.tar.gz               corescope/config*.json, compose files, every .env
#   livemap.tar.gz              newest archive livemap wrote to livemap/backup
#   meshtexas-repeaters.sql     D1 export (needs CLOUDFLARE_API_TOKEN in scripts/.env)
#   ghost-mysql.sql.zst         Ghost database dump (mysqldump --single-transaction)
#   ghost.tar.gz                Ghost compose.yaml, .env and content/ (images, themes)
# then prunes run folders older than $RETENTION_DAYS. Files are root:adam,
# 0640, so the Unraid pull (key restricted to read-only rrsync) can read them.
#
# Any failure sends an ntfy alert (scripts/notify.sh) and exits non-zero, which
# also marks meshtexas-backup.service failed. Run by meshtexas-backup.timer.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BACKUP_ROOT="${BACKUP_ROOT:-/mnt/backups/meshtexas}"
RETENTION_DAYS="${RETENTION_DAYS:-3}"
RUN_DIR="$BACKUP_ROOT/$(date +%Y-%m-%d_%H%M)"
TOOLS_IMAGE="alpine:3.20"

. "$SCRIPT_DIR/notify.sh"

# Not shell-sourcing .env (see notify.sh): read the one var needed.
CLOUDFLARE_API_TOKEN=""
if [ -f "$SCRIPT_DIR/.env" ]; then
  CLOUDFLARE_API_TOKEN="$(sed -n 's/^CLOUDFLARE_API_TOKEN=//p' "$SCRIPT_DIR/.env" | tail -n1)"
fi

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

step="starting"
fail() {
  log "ERROR during: $step"
  notify "Backup failed" 5 "rotating_light,floppy_disk" \
    "MeshTexas backup failed on $(hostname) during: $step. Check: journalctl -u meshtexas-backup"
}
trap fail ERR

step="checking the backup drive"
mountpoint -q /mnt/backups || { log "ERROR: /mnt/backups is not mounted"; false; }
mkdir -p "$RUN_DIR"
chown root:adam "$BACKUP_ROOT" "$RUN_DIR"
chmod 750 "$BACKUP_ROOT" "$RUN_DIR"
cd "$PROJECT_DIR"

# sqlite_copy <data dir> <db file> <output name> <check pragma>
# Reads the live DB through a read-only mount. VACUUM INTO copies one consistent
# read snapshot in a single pass. (.backup restarted on every write to the source
# and never finished on the 6 GB, constantly-written meshcore.db.)
sqlite_copy() {
  local dir=$1 db=$2 out=$3 check=$4
  docker run --rm -v "$dir:/src:ro" -v "$RUN_DIR:/out" "$TOOLS_IMAGE" sh -euc "
    apk add -q sqlite zstd >/dev/null
    sqlite3 'file:/src/$db?mode=ro' \"VACUUM INTO '/out/$out'\"
    result=\$(sqlite3 /out/$out 'PRAGMA $check;')
    [ \"\$result\" = ok ] || { echo \"$check on $out: \$result\" >&2; exit 1; }
  "
}

step="CoreScope database"
log "Backing up CoreScope database..."
sqlite_copy "$PROJECT_DIR/corescope/data" meshcore.db corescope-meshcore.db quick_check

step="CoreScope user accounts"
log "Backing up CoreScope user accounts..."
sqlite_copy "$PROJECT_DIR/corescope/data" users.db corescope-users.db integrity_check

step="broker abuse-detection database"
if [ -f broker/data/abuse-detection.db ]; then
  log "Backing up broker abuse-detection database..."
  sqlite_copy "$PROJECT_DIR/broker/data" abuse-detection.db broker-abuse-detection.db integrity_check
else
  log "NOTE: no broker/data/abuse-detection.db yet"
fi

step="compressing databases"
log "Compressing database copies..."
docker run --rm -v "$RUN_DIR:/out" "$TOOLS_IMAGE" sh -euc '
  apk add -q zstd >/dev/null
  zstd -q -T0 -3 --rm /out/corescope-meshcore.db /out/corescope-users.db
  zstd -q -t /out/corescope-meshcore.db.zst /out/corescope-users.db.zst
'

step="config and secrets"
log "Backing up config, compose files and .env files..."
tar -czf "$RUN_DIR/config.tar.gz" \
  corescope/config.json $(ls corescope/config.test.json 2>/dev/null) \
  docker-compose.yml $(ls docker-compose.test.yml 2>/dev/null) \
  $(find . -maxdepth 2 -name .env -type f | sed 's|^\./||')

step="livemap state"
latest_livemap="$(ls -t livemap/backup/*.tar.gz 2>/dev/null | head -n1 || true)"
if [ -n "$latest_livemap" ]; then
  log "Copying newest livemap archive ($(basename "$latest_livemap"))..."
  cp "$latest_livemap" "$RUN_DIR/livemap.tar.gz"
else
  log "NOTE: no livemap archive yet"
fi

step="D1 registry export"
if [ -z "$CLOUDFLARE_API_TOKEN" ]; then
  log "NOTE: CLOUDFLARE_API_TOKEN not set in scripts/.env — skipping D1 export"
else
  log "Exporting meshtexas-repeaters D1 database..."
  docker run --rm \
    -e CLOUDFLARE_API_TOKEN="$CLOUDFLARE_API_TOKEN" \
    -e CLOUDFLARE_ACCOUNT_ID="e472a5fc5a46bc27f25d7fe343cd58e8" \
    -v "$RUN_DIR:/backup" \
    node:22-alpine \
    npx --yes wrangler@4.112.0 d1 export meshtexas-repeaters --remote --output /backup/meshtexas-repeaters.sql >/dev/null
fi

step="Ghost database"
GHOST_DIR="/opt/stacks/ghost"
if [ -f "$GHOST_DIR/compose.yaml" ]; then
  log "Dumping Ghost database..."
  docker compose -f "$GHOST_DIR/compose.yaml" exec -T db sh -c \
    'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers --no-tablespaces ghost 2>/dev/null' \
    | zstd -q -T0 -3 > "$RUN_DIR/ghost-mysql.sql.zst"
  zstd -q -t "$RUN_DIR/ghost-mysql.sql.zst"
  zstd -dc "$RUN_DIR/ghost-mysql.sql.zst" | tail -n1 | grep -q 'Dump completed' \
    || { log "ERROR: Ghost dump is incomplete"; false; }

  step="Ghost content"
  log "Backing up Ghost content and config..."
  tar -czf "$RUN_DIR/ghost.tar.gz" -C "$GHOST_DIR" --exclude=content/logs \
    compose.yaml .env content
else
  log "NOTE: no Ghost stack at $GHOST_DIR"
fi

step="permissions"
chown -R root:adam "$RUN_DIR"
find "$RUN_DIR" -type f -exec chmod 640 {} +

step="pruning old backups"
log "Pruning run folders older than $RETENTION_DAYS days..."
find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??_????' \
  -mmin "+$((RETENTION_DAYS * 1440))" -exec rm -rf {} +

log "Backup complete: $RUN_DIR ($(du -sh "$RUN_DIR" | cut -f1))"
ls -la "$RUN_DIR"
