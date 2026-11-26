#!/usr/bin/env bash
# =============================================================================
# compose 环境的 PostgreSQL 逻辑备份与恢复演练（K8S 由 CronJob postgres-backup 负责，见 deploy/k8s/base/infra/postgres-backup.yaml）
#
#   scripts/pg-backup.sh backup          # pg_dump -Fc 到 backups/simple-<UTC 时间>.dump（保留最近 KEEP=7 份）
#   scripts/pg-backup.sh restore-check   # 把最新备份恢复到临时库 simple_restore_check，对比关键表行数后删除临时库
#
# 在当前 Patroni 主库容器内（scripts/lib/compose-ha.sh 的 pg_exec）执行 pg_dump / pg_restore（版本与服务器一致），经标准输入输出传文件，宿主机无需安装客户端。
# 以超级用户 postgres 连接（逻辑备份需要读取所有 schema；pg_monitor 等只读角色权限不够）。
# 官方文档：
#   pg_dump     https://www.postgresql.org/docs/current/app-pgdump.html
#   pg_restore  https://www.postgresql.org/docs/current/app-pgrestore.html
#   备份策略    https://www.postgresql.org/docs/current/backup.html
# 恢复到正式库（灾难恢复）的步骤见 docs/runbooks/backup-restore.md。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="${BACKUP_DIR:-$ROOT/backups}"; KEEP="${KEEP:-7}"
# shellcheck source=lib/compose-ha.sh
source "$ROOT/scripts/lib/compose-ha.sh"
pg() { pg_exec "$@"; }        # 主库容器内以 postgres 经本地 socket 连接（pg_hba local trust），免密码

case "${1:-}" in
  backup)
    mkdir -p "$DIR"; f="$DIR/simple-$(date -u +%Y%m%dT%H%M%SZ).dump"
    # 先写 .partial，校验可读后再改名：目录中只出现完整的备份
    pg pg_dump -U postgres -d simple --format=custom --compress=zstd:3 --no-owner > "$f.partial"
    pg pg_restore --list < "$f.partial" > /dev/null
    mv "$f.partial" "$f"; echo "backup ok: $f ($(du -h "$f" | cut -f1))"
    ls -1t "$DIR"/simple-*.dump | tail -n +$((KEEP + 1)) | xargs -r rm -v --
    ;;
  restore-check)
    f="$(ls -1t "$DIR"/simple-*.dump 2>/dev/null | head -1)"; [[ -n "$f" ]] || { echo "no backup in $DIR" >&2; exit 1; }
    echo "restore from $f"
    pg dropdb -U postgres --if-exists simple_restore_check
    pg createdb -U postgres simple_restore_check
    pg pg_restore -U postgres --dbname=simple_restore_check --no-owner --exit-on-error < "$f"
    q="select (select count(*) from order_svc.orders), (select count(*) from order_svc.outbox), (select count(*) from catalog.products), (select count(*) from public.schema_migrations)"
    r="$(pg psql -U postgres -d simple_restore_check -Atc "$q")"; l="$(pg psql -U postgres -d simple -Atc "$q")"
    echo "orders|outbox|products|migrations  restored: $r   live: $l"
    pg dropdb -U postgres simple_restore_check
    # 备份之后线上可能又有新订单，所以只要求恢复库的 migrations 与 products 和线上一致、orders 不多于线上
    IFS='|' read -r ro _ rp rm <<< "$r"; IFS='|' read -r lo _ lp lm <<< "$l"
    [[ "$rm" == "$lm" && "$rp" == "$lp" && "$ro" -le "$lo" ]] && echo "RESTORE CHECK OK" || { echo "RESTORE CHECK FAIL" >&2; exit 1; }
    ;;
  *) sed -n '2,14p' "$0"; exit 2 ;;
esac
