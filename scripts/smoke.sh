#!/usr/bin/env bash
# =============================================================================
# 端到端冒烟测试：scripts/smoke.sh
# =============================================================================
# 验证链路：HTTP 下单 → order(Go) → pricing(C++ bRPC, gRPC 协议) → promotion(C++ bRPC, baidu_std)
#           → inventory(Go gRPC) 预占 → place_order 存储函数写订单+outbox
#           → relay → RabbitMQ → inventory 消费（inbox 幂等）→ 预占 confirmed
#           → 支付回调(C payment-adapter, HMAC 验签) → payment_svc.outbox → payment.succeeded/failed
#           → order 消费 → 订单 paid / cancelled → inventory 释放预占、notification 发通知
#           另外：risk(C++) 大额拒单 → 403；recommendation(C++ + pgvector) 相似商品
# 依赖：curl、python3（仅用于解析 JSON），以及已 `docker compose up` 的环境
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
C=(docker compose -f "$ROOT/deploy/compose/compose.yaml")
ORDER="${ORDER_URL:-http://localhost:8081}"
ALICE=019abb00-0000-7000-8000-000000000001
KB=019abb00-0000-7000-8000-000000000101
MS=019abb00-0000-7000-8000-000000000102
# shellcheck source=lib/compose-ha.sh
source "$ROOT/scripts/lib/compose-ha.sh"   # pg_exec / rmq_exec：在当前主库 / 存活的 RabbitMQ 节点上执行
psql() { pg_exec psql -U postgres -d simple -tAc "$1"; }
# 从 deploy/compose/.env（scripts/gen-secrets.py 生成）读取一个值；同名环境变量优先
envval() { local v="${!1:-}"; [[ -n "$v" ]] && { echo "$v"; return; }; sed -n "s/^$1=//p" "$ROOT/deploy/compose/.env" 2>/dev/null; }
RMQ_USER="$(envval RABBITMQ_USER)"; RMQ_PASS="$(envval RABBITMQ_PASSWORD)"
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
rmq_exec rabbitmqadmin -u "$RMQ_USER" -p "$RMQ_PASS" publish exchange=simple.events routing_key=order.created \
   properties="{\"message_id\":\"$eid\",\"type\":\"order.created\"}" payload="{\"order_id\":\"$oid\"}" >/dev/null 2>&1 \
   || rmq_exec rabbitmqadmin --username "$RMQ_USER" --password "$RMQ_PASS" publish message --exchange simple.events --routing-key order.created \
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

PAY="${PAYMENT_URL:-http://localhost:8085}"
SECRET="$(envval PAYMENT_HMAC_SECRET)"
[[ -n "$SECRET" ]] || fail "PAYMENT_HMAC_SECRET not found (run scripts/gen-secrets.py)"
BOB=019abb00-0000-7000-8000-000000000002
# 计算 HMAC-SHA256(body) 并回调 payment-adapter；输出 HTTP 状态码
pay() {
  local sig
  sig=$(python3 -c 'import hmac,hashlib,sys;print(hmac.new(sys.argv[1].encode(),sys.argv[2].encode(),hashlib.sha256).hexdigest())' "$SECRET" "$1")
  curl -s -o /dev/null -w '%{http_code}' -X POST "$PAY/v1/payments/callback" -H "X-Signature: $sig" \
       -H 'traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01' -d "$1"
}
wait_sql() {  # wait_sql <sql> <expected>
  local v=""
  for _ in $(seq 1 50); do v=$(psql "$1"); [[ "$v" == "$2" ]] && return 0; sleep 0.2; done
  fail "$1 → '$v' (expected '$2')"
}
total=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["total_cents"])' <<<"$resp")

echo "6) 支付成功回调（HMAC 签名）→ 订单 paid → 通知 order_paid"
pbody=$(printf '{"order_id":"%s","amount_cents":%s,"status":"succeeded","provider_txn_id":"txn-%s"}' "$oid" "$total" "$key")
code=$(pay "$pbody"); echo "   callback → $code"; [[ "$code" == "200" ]] || fail "callback $code"
wait_sql "SELECT status FROM order_svc.orders WHERE id = '$oid'" "paid"
wait_sql "SELECT count(*) FROM notification_svc.notifications WHERE order_id = '$oid' AND template = 'order_paid'" "1"
echo "   payment outbox: $(psql "SELECT status || ' traceparent=' || coalesce(headers->>'traceparent','-') FROM payment_svc.outbox WHERE payload->>'order_id' = '$oid'")"

echo "7) 重放同一回调 → 幂等（payments 仍 1 行，outbox 仍 1 行）；错误签名 → 401"
code=$(pay "$pbody"); [[ "$code" == "200" ]] || fail "replay $code"
[[ "$(psql "SELECT count(*) FROM payment_svc.payments WHERE order_id = '$oid'")" == "1" ]] || fail "duplicate payment row"
[[ "$(psql "SELECT count(*) FROM payment_svc.outbox WHERE payload->>'order_id' = '$oid'")" == "1" ]] || fail "duplicate payment event"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$PAY/v1/payments/callback" -H 'X-Signature: deadbeef' -d "$pbody")
[[ "$code" == "401" ]] || fail "bad signature → $code"; echo "   replay 200 (no-op), bad signature 401 ✔"

echo "8) 支付失败 → 订单 cancelled → 预占 released（补偿）→ 通知 order_cancelled"
r2=$(curl -fsS -X POST "$ORDER/v1/orders" -d "$(printf '{"customer_id":"%s","items":[{"product_id":"%s","quantity":1}],"ship_to":{"lon":116.40,"lat":39.90}}' "$BOB" "$MS")")
oid3=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["order_id"])' <<<"$r2")
t3=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["total_cents"])' <<<"$r2")
wait_sql "SELECT string_agg(DISTINCT status, ',') FROM inventory_svc.reservations WHERE order_id = '$oid3'" "confirmed"
code=$(pay "$(printf '{"order_id":"%s","amount_cents":%s,"status":"failed","provider_txn_id":"txn-fail-%s"}' "$oid3" "$t3" "$key")")
[[ "$code" == "200" ]] || fail "failed callback $code"
wait_sql "SELECT status FROM order_svc.orders WHERE id = '$oid3'" "cancelled"
wait_sql "SELECT string_agg(DISTINCT status, ',') FROM inventory_svc.reservations WHERE order_id = '$oid3'" "released"
wait_sql "SELECT count(*) FROM notification_svc.notifications WHERE order_id = '$oid3' AND template = 'order_cancelled'" "1"
echo "   order $oid3 cancelled, reservation released ✔"

echo "9) 风控（C++ risk）：大额订单（MN-001 × 40 ≈ 63960 元）→ HTTP 403"
MN=019abb00-0000-7000-8000-000000000103
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$ORDER/v1/orders" \
  -d "$(printf '{"customer_id":"%s","items":[{"product_id":"%s","quantity":40}],"ship_to":{"lon":121.47,"lat":31.23}}' "$BOB" "$MN")")
echo "   → $code"; [[ "$code" == "403" ]] || fail "expected 403 from risk reject, got $code"

echo "10) 推荐（C++ recommendation + pgvector HNSW）：与 KB-001 相似的商品"
rec=$(curl -fsS -X POST "${RECO_URL:-http://localhost:8004}/simple.recommendation.v1.RecommendationService/Similar" \
  -H 'Content-Type: application/json' -d "{\"product_id\":\"$KB\",\"limit\":3}")
echo "   $rec"
[[ "$(python3 -c 'import json,sys;print(len(json.load(sys.stdin)["products"]))' <<<"$rec")" == "3" ]] || fail "recommendation"

echo "SMOKE OK  order_id=$oid"
