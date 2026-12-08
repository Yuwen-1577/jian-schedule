#!/usr/bin/env bash
# PostgreSQL 每日自动备份脚本（保留最近 14 天压缩备份）
# Crontab 示例（每天凌晨 03:30 自动备份）：
#   30 3 * * * /opt/jian-schedule/deploy/scripts/backup-db.sh >> /var/log/ss-backup.log 2>&1
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/backups"
mkdir -p "$BACKUP_DIR"

STAMP="$(date +%Y%m%d_%H%M%S)"
OUT_FILE="$BACKUP_DIR/simple_schedule_${STAMP}.sql.gz"

docker exec ss_db pg_dump -U postgres -d postgres --no-owner --no-acl | gzip -9 > "$OUT_FILE"
chmod 600 "$OUT_FILE"
find "$BACKUP_DIR" -name 'simple_schedule_*.sql.gz' -mtime +14 -delete

echo "[$(date -Iseconds)] Backup OK: $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"
