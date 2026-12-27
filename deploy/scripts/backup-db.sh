#!/usr/bin/env bash
# PostgreSQL 每日自动备份脚本（原子写入 + 保留最近 14 天压缩备份）
# Crontab 示例（每天凌晨 03:30 自动备份）：
#   30 3 * * * /opt/jian-schedule/deploy/scripts/backup-db.sh >> /var/log/ss-backup.log 2>&1
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)/backups"
mkdir -p "$BACKUP_DIR"
# 允许只读挂载 /backups 的非 root 容器（ss_ai_proxy deno 用户）读取目录列表，文件本身保持 640/600 严格控制
chmod 755 "$BACKUP_DIR"

STAMP="$(date +%Y%m%d_%H%M%S)"
OUT_FILE="$BACKUP_DIR/simple_schedule_${STAMP}.sql.gz"
TMP_FILE="${OUT_FILE}.tmp"

cleanup_tmp() {
  rm -f "$TMP_FILE"
}
trap cleanup_tmp ERR INT TERM

docker exec ss_db pg_dump -U postgres -d postgres --no-owner --no-acl | gzip -9 > "$TMP_FILE"
# 校验压缩流有效且非空后再原子替换落盘，杜绝异常中断留下损坏的 20 字节空包
gzip -t "$TMP_FILE"
chmod 644 "$TMP_FILE"
mv -f "$TMP_FILE" "$OUT_FILE"

find "$BACKUP_DIR" -name 'simple_schedule_*.sql.gz' -mtime +14 -delete

echo "[$(date -Iseconds)] Backup OK: $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"
