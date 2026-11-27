#!/usr/bin/env bash
# =============================================================================
# 压测 / 演练后的端到端对账（compose 或 K8S）：订单 ↔ outbox ↔ RabbitMQ/Kafka 消费者 inbox ↔ 预占 ↔ 库存 ↔ 通知
#   用法：scripts/reconcile.sh [--target compose|k8s] '<起始时间 timestamptz>'     例：scripts/reconcile.sh "$(date -u +%FT%TZ)"
#   --target k8s：经 kubectl exec 到 CNPG 当前主库执行（与 scripts/seed-load.sh --target k8s 相同），
#     Kafka 积压取自 kind 映射的 Prometheus（127.0.0.1:19090）；默认 compose
#   先等 outbox 两条投递链路排空（最多 180s），再对“起始时间之后创建的订单”逐项核对；任何一项非 0 → 退出码 1。
#   库存核对是全量的：stock.reserved 必须等于该 (商品, 仓库) 上 held + confirmed 预占之和。
# 写法：全部是集合运算（先聚合再关联）。逐行关联子查询的旧写法在真实数据集（8.8 万库存行 × 105 万预占，
#   预占表没有 (product_id, warehouse_id) 索引）上 120s 超时仍未完成，集合写法约 0.4s（docs/db-performance.md）。
# Kafka 消费积压取自 Prometheus（compose 需 --profile obs；K8S 为 Strimzi 的 Kafka Exporter）：sum(clamp_min(kafka_consumergroup_lag, 0))。
#   clamp_min：分区从未收到过消息时消费组没有已提交位移，kafka_exporter 报 -1（kafka-consumer-groups.sh 对同一分区显示 LAG "-"，
#   实测全新 compose 只下 4 单时 6 个分区里有 2 个为 -1，真实积压是 0）。负数不是积压，不钳到 0 会让总和变成 -2 而对账误报失败。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
target=compose
if [[ "${1:-}" == --target ]]; then target=$2; shift 2; fi
SINCE="${1:?usage: scripts/reconcile.sh [--target compose|k8s] '<since timestamptz>'}"
case "$target" in
  compose)
    # shellcheck source=lib/compose-ha.sh
    source scripts/lib/compose-ha.sh
    PROM_URL=localhost:9090
    psql_() { pg_exec psql -U postgres -d simple -v ON_ERROR_STOP=1 -At -v since="$SINCE" "$@"; } ;;
  k8s)
    NS=${NS:-simple}
    PRIMARY="$(kubectl -n "$NS" get cluster postgres -o jsonpath='{.status.currentPrimary}')"
    PROM_URL=127.0.0.1:19090
    psql_() { kubectl -n "$NS" exec -i "$PRIMARY" -c postgres -- psql -U postgres -d simple -v ON_ERROR_STOP=1 -At -v since="$SINCE" "$@"; } ;;
  *) echo "--target must be compose or k8s" >&2; exit 2 ;;
esac

for _ in $(seq 1 60); do
  # 只数 pending / dead，各自命中部分索引（outbox_pending_idx / outbox_dead_idx / payment_outbox_*_idx）。
  # 旧写法 status <> 'published' 用不上任何索引：真实数据下 payment_svc.outbox 有 57.5 万行历史，
  # 每次轮询都整表顺序扫描（pg_stat_user_tables.seq_tup_read 一轮 +172 万）。三种状态由 CHECK 约束限定，两者等价。
  pending="$(psql_ -c "SELECT (SELECT count(*) FROM order_svc.outbox WHERE status = 'pending')
                            + (SELECT count(*) FROM order_svc.outbox WHERE status = 'dead')
                            + (SELECT count(*) FROM order_svc.outbox WHERE kafka_published_at IS NULL)
                            + (SELECT count(*) FROM payment_svc.outbox WHERE status = 'pending')
                            + (SELECT count(*) FROM payment_svc.outbox WHERE status = 'dead')" </dev/null)"
  [[ "$pending" == 0 ]] && break
  sleep 3
done

out="$(psql_ <<'SQL'
-- orders 没有单独的 created_at 索引；订单 id 是 UUIDv7（前 48 位为毫秒时间戳，RFC 9562 §5.7），
-- 加一个“since 前 5 分钟”的主键下界就能走主键范围扫描（实测服务端生成的 id 与 created_at 最多差 0.45 s），
-- created_at 条件仍保留，结果与只按 created_at 过滤完全相同。真实数据 63 万单时旧写法每次对账顺序扫描 orders 3 次。
WITH o AS (SELECT id, status FROM order_svc.orders
            WHERE id >= (SELECT (substr(h, 1, 8) || '-' || substr(h, 9, 4) || '-7000-8000-000000000000')::uuid
                           FROM (SELECT lpad(to_hex(floor(extract(epoch FROM :'since'::timestamptz - interval '5 minutes') * 1000)::bigint),
                                             12, '0') AS h) b)
              AND created_at >= :'since'),
ev AS (SELECT ob.id, ob.aggregate_id, ob.status, ob.kafka_published_at
         FROM order_svc.outbox ob JOIN o ON ob.aggregate_id = o.id
        WHERE ob.aggregate_type = 'order' AND ob.event_type = 'order.created'),
res AS (SELECT product_id, warehouse_id, sum(quantity) AS q FROM inventory_svc.reservations
         WHERE status IN ('held','confirmed') GROUP BY 1, 2)
SELECT 'orders='                     || (SELECT count(*) FROM o)
 || ' created_events='               || (SELECT count(*) FROM ev)
 || ' missing_created_event='        || (SELECT count(*) FROM o WHERE NOT EXISTS (SELECT 1 FROM ev WHERE ev.aggregate_id = o.id))
 || ' unpublished='                  || (SELECT count(*) FROM ev WHERE status <> 'published')
 || ' kafka_unpublished='            || (SELECT count(*) FROM ev WHERE kafka_published_at IS NULL)
 || ' inv_inbox_missing='            || (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM inventory_svc.inbox i WHERE i.event_id = ev.id))
 || ' notif_inbox_missing='          || (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM notification_svc.inbox i WHERE i.event_id = ev.id))
 || ' analytics_inbox_missing='      || (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM analytics_svc.inbox i WHERE i.event_id = ev.id))
 || ' reservations_not_confirmed='   || (SELECT count(*) FROM inventory_svc.reservations r JOIN o ON r.order_id = o.id
                                         WHERE o.status <> 'cancelled' AND r.status <> 'confirmed')
 || ' orders_without_reservation='   || (SELECT count(*) FROM o WHERE NOT EXISTS (SELECT 1 FROM inventory_svc.reservations r WHERE r.order_id = o.id))
 || ' stock_mismatch='               || (SELECT count(*) FROM inventory_svc.stock s LEFT JOIN res USING (product_id, warehouse_id)
                                         WHERE s.reserved <> coalesce(res.q, 0))
 || ' dup_notifications='            || (SELECT count(*) FROM (SELECT n.order_id FROM notification_svc.notifications n JOIN o ON n.order_id = o.id
                                          GROUP BY n.order_id, n.template HAVING count(*) > 1) x)
SQL
)"
echo "$out"
lag="$(curl -fs "$PROM_URL/api/v1/query?query=sum(clamp_min(kafka_consumergroup_lag,0))" 2>/dev/null \
  | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "n/a")' 2>/dev/null || echo n/a)"
echo "kafka_lag=$lag"
# orders / created_events 之外的计数都必须为 0；created_events 必须等于 orders
python3 - "$out" "$lag" <<'PY'
import sys
kv = dict(x.split("=") for x in sys.argv[1].split())
bad = [k for k, v in kv.items() if k not in ("orders", "created_events") and v != "0"]
if kv["orders"] != kv["created_events"]:
    bad.append("orders!=created_events")
if sys.argv[2] not in ("0", "n/a"):
    bad.append("kafka_lag")
print("RECONCILE OK" if not bad else "RECONCILE FAILED: " + ",".join(bad))
sys.exit(1 if bad else 0)
PY
