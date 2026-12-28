#!/usr/bin/env bash
# PostgreSQL 每日自动备份脚本（原子写入 + 严格 600 权限 + 独立安全元数据清单 + 保留最近 14 天）
# Crontab 示例（每天凌晨 03:30 自动备份）：
#   30 3 * * * /opt/jian-schedule/deploy/scripts/backup-db.sh >> /var/log/ss-backup.log 2>&1
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BACKUP_DIR="$DEPLOY_DIR/backups"
META_DIR="$DEPLOY_DIR/backup-meta"

mkdir -p "$BACKUP_DIR" "$META_DIR"
chmod 700 "$BACKUP_DIR"
chmod 755 "$META_DIR"

STAMP="$(date +%Y%m%d_%H%M%S)"
OUT_FILE="$BACKUP_DIR/simple_schedule_${STAMP}.sql.gz"
TMP_FILE="${OUT_FILE}.tmp"

cleanup_tmp() {
  rm -f "$TMP_FILE"
}
trap cleanup_tmp ERR INT TERM

# 保留完整 ACL（不再使用 --no-acl），避免灾难恢复后丢失 REVOKE 权限收口（INFRA-01）
docker exec ss_db pg_dump -U postgres -d postgres --no-owner | gzip -9 > "$TMP_FILE"
gzip -t "$TMP_FILE"
chmod 600 "$TMP_FILE"
mv -f "$TMP_FILE" "$OUT_FILE"

find "$BACKUP_DIR" -name 'simple_schedule_*.sql.gz' -mtime +14 -delete

# 仅将脱敏后的备份元数据清单写入独立目录 backup-meta，ai-proxy 容器完全不可见 .sql.gz 正文
MANIFEST_TMP="$META_DIR/backups-manifest.json.tmp"
python3 - "$BACKUP_DIR" "$MANIFEST_TMP" <<'PY'
import datetime, json, os, sys
backup_dir, out_path = sys.argv[1], sys.argv[2]
items = []
for name in os.listdir(backup_dir):
    if not name.endswith(".sql.gz"):
        continue
    full = os.path.join(backup_dir, name)
    if not os.path.isfile(full):
        continue
    st = os.stat(full)
    mtime = datetime.datetime.fromtimestamp(st.st_mtime, tz=datetime.timezone.utc).isoformat().replace("+00:00", "Z")
    items.append({"name": name, "sizeBytes": st.st_size, "modifiedAt": mtime})
items.sort(key=lambda x: x["modifiedAt"], reverse=True)
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(items[:20], f, ensure_ascii=False)
PY
chmod 644 "$MANIFEST_TMP"
mv -f "$MANIFEST_TMP" "$META_DIR/backups-manifest.json"

echo "[$(date -Iseconds)] Backup OK: $OUT_FILE ($(du -h "$OUT_FILE" | cut -f1))"
