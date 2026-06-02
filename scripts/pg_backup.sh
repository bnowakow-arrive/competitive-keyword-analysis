#!/usr/bin/env bash
#
# Daily full backup of the arrive_intel Postgres database (runs pg_dump inside
# the podman container) into ./backups, keeping the last 30 days of dumps.
#
# Installed as a macOS LaunchAgent (com.arrive.intel.pgbackup) that fires daily
# at 12:00. Safe to run by hand too:  ./scripts/pg_backup.sh
#
set -euo pipefail

# launchd gives a minimal PATH; pin the tools we need.
export PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

PROJECT_DIR="/Users/stephenmcquinn/competitive-keyword-analysis"
BACKUP_DIR="$PROJECT_DIR/backups"
CONTAINER="arrive-intel-postgres"
DB="arrive_intel"
DB_USER="arrive"
RETENTION_DAYS=30
MACHINE="podman-machine-default"

mkdir -p "$BACKUP_DIR"
LOGFILE="$BACKUP_DIR/backup.log"
TIMESTAMP="$(date '+%Y-%m-%d_%H%M%S')"
OUTFILE="$BACKUP_DIR/arrive_intel_${TIMESTAMP}.sql.gz"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >>"$LOGFILE"; }

fail() { log "ERROR: $*"; rm -f "$OUTFILE"; exit 1; }

log "=== backup run starting ==="

command -v podman >/dev/null 2>&1 || fail "podman not found on PATH"

# Ensure the podman VM is running (best effort — it may already be up).
if ! podman machine inspect "$MACHINE" --format '{{.State}}' 2>/dev/null | grep -q running; then
  log "podman machine not running; attempting to start it..."
  podman machine start "$MACHINE" >>"$LOGFILE" 2>&1 || fail "could not start podman machine"
  sleep 5
fi

# Ensure the Postgres container is running.
if ! podman ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  if podman container exists "$CONTAINER"; then
    log "container $CONTAINER stopped; starting it..."
    podman start "$CONTAINER" >>"$LOGFILE" 2>&1 || fail "could not start container $CONTAINER"
    sleep 5
  else
    fail "container $CONTAINER does not exist — bring the DB up first (podman-compose up -d postgres)"
  fi
fi

# Wait until Postgres is accepting connections (max ~30s).
for i in $(seq 1 15); do
  if podman exec "$CONTAINER" pg_isready -U "$DB_USER" -d "$DB" >/dev/null 2>&1; then
    break
  fi
  [ "$i" -eq 15 ] && fail "Postgres not ready after 30s"
  sleep 2
done

log "running pg_dump of '$DB'..."
# --clean --if-exists makes the dump safe to restore over an existing DB.
if podman exec "$CONTAINER" pg_dump -U "$DB_USER" -d "$DB" --clean --if-exists 2>>"$LOGFILE" | gzip >"$OUTFILE"; then
  # A valid gzip'd dump is never near-empty; guard against a silent failure.
  SIZE_BYTES=$(stat -f %z "$OUTFILE" 2>/dev/null || echo 0)
  [ "$SIZE_BYTES" -lt 100 ] && fail "dump looks empty (${SIZE_BYTES} bytes)"
  log "backup OK -> $OUTFILE ($(du -h "$OUTFILE" | cut -f1))"
else
  fail "pg_dump failed"
fi

# Prune dumps older than the retention window.
DELETED=$(find "$BACKUP_DIR" -maxdepth 1 -name 'arrive_intel_*.sql.gz' -type f -mtime +"$RETENTION_DAYS" -print -delete | wc -l | tr -d ' ')
log "pruned $DELETED dump(s) older than $RETENTION_DAYS days; $(find "$BACKUP_DIR" -maxdepth 1 -name 'arrive_intel_*.sql.gz' | wc -l | tr -d ' ') remain"
log "=== backup run finished ==="
