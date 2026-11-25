#!/usr/bin/env bash
# =============================================================================
# 端到端冒烟测试：scripts/smoke.sh
# =============================================================================
# 验证链路：HTTP 下单 → order(Go) → pricing(C++ bRPC, gRPC 协议) → promotion(C++ bRPC, baidu_std)
#           → inventory(Go gRPC) 预占 → place_order 存储函数写订单+outbox
#           → relay → RabbitMQ → inventory 消费（inbox 幂等）→ 预占 confirmed
# 依赖：curl、python3（仅用于解析 JSON），以及已 `docker compose up` 的环境
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
C=(docker compose -f "$ROOT/deploy/compose/compose.yaml")
ORDER="${ORDER_URL:-http://localhost:8081}"
ALICE=019abb00-0000-7000-8000-000000000001
KB=019abb00-0000-7000-8000-000000000101
MS=019abb00-0000-7000-8000-000000000102
psql() { "${C[@]}" exec -T postgres psql -U postgres -d simple -tAc "$1"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

key="smoke-$(date +%s%N)"
body=$(printf '{"customer_id":"%s","items":[{"product_id":"%s","quantity":2},{"product_id":"%s","quantity":1}],"ship_to":{"lon":120.1551,"lat":30.2741}}' "$ALICE" "$KB" "$MS")

echo "1) 下单（Idempotency-Key=$key）"
resp=$(curl -fsS -X POST "$ORDER/v1/orders" -H "Idempotency-Key: $key" -d "$body")
echo "$resp"
oid=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["order_id"])' <<<"$resp")
degraded=$(python3 -c 'import json,sys;print(json.load(sys.stdin).get("pricing_degraded",False))' <<<"$resp")
[[ "$degraded" == "False" ]] || fail "pricing degraded (pricing/promotion unreachable?)"
[[ "$(python3 -c 'import json,sys;print(json.load(sys.stdin).get("discount_cents",0))' <<<"$resp")" != "0" ]] || fail "expected promotion discount"

echo "2) 同一幂等键重复下单 → 应返回同一订单"
oid2=$(curl -fsS -X POST "$ORDER/v1/orders" -H "Idempotency-Key: $key" -d "$body" | python3 -c 'import json,sys;print(json.load(sys.stdin)["order_id"])')
[[ "$oid" == "$oid2" ]] || fail "idempotency broken: $oid != $oid2"

echo "3) 等待 outbox 投递与 inventory 消费"
for _ in $(seq 1 50); do
  st=$(psql "SELECT string_agg(DISTINCT status, ',') FROM inventory_svc.reservations WHERE order_id = '$oid'")
  [[ "$st" == "confirmed" ]] && break
  sleep 0.2
done
[[ "$st" == "confirmed" ]] || fail "reservation status=$st (expected confirmed)"
echo "   outbox: $(psql "SELECT status FROM order_svc.outbox WHERE aggregate_id = '$oid'")"
echo "   reservations: $(psql "SELECT string_agg(w.code || ':' || r.quantity || ':' || r.status, ' ') FROM inventory_svc.reservations r JOIN inventory_svc.warehouses w ON w.id = r.warehouse_id WHERE r.order_id = '$oid'")"

echo "4) inbox 幂等：重复投递同一事件 → 不应重复生效"
eid=$(psql "SELECT id FROM order_svc.outbox WHERE aggregate_id = '$oid'")
"${C[@]}" exec -T rabbitmq rabbitmqadmin -u simple -p simple publish exchange=simple.events routing_key=order.created \
   properties="{\"message_id\":\"$eid\",\"type\":\"order.created\"}" payload="{\"order_id\":\"$oid\"}" >/dev/null 2>&1 \
   || "${C[@]}" exec -T rabbitmq rabbitmqadmin --username simple --password simple publish message --exchange simple.events --routing-key order.created \
        --payload "{\"order_id\":\"$oid\"}" --properties "{\"message_id\":\"$eid\",\"type\":\"order.created\"}" >/dev/null
sleep 1
n=$(psql "SELECT count(*) FROM inventory_svc.inbox WHERE event_id = '$eid'")
[[ "$n" == "1" ]] || fail "inbox rows=$n"
"${C[@]}" logs --since 5s inventory 2>/dev/null | grep -q '"result":"duplicate"' && echo "   duplicate detected by inbox ✔"

echo "5) 库存不足 → HTTP 409（临时把 CB-001 的可用库存清零，测试后恢复）"
CB=019abb00-0000-7000-8000-000000000105
psql "UPDATE inventory_svc.stock SET on_hand = reserved WHERE product_id = '$CB'" >/dev/null
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$ORDER/v1/orders" \
  -d "$(printf '{"customer_id":"%s","items":[{"product_id":"%s","quantity":1}],"ship_to":{"lon":121.47,"lat":31.23}}' "$ALICE" "$CB")")
psql "UPDATE inventory_svc.stock SET on_hand = 100000 WHERE product_id = '$CB'" >/dev/null
echo "   → $code"
[[ "$code" == "409" ]] || fail "expected 409, got $code"

echo "SMOKE OK  order_id=$oid"
