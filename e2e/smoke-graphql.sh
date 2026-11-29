#!/usr/bin/env bash
# =============================================================================
# GraphQL BFF 冒烟测试：e2e/smoke-graphql.sh
# =============================================================================
# 经 BFF（默认 http://localhost:4000/graphql，也可设 GRAPHQL_URL=http://localhost:8088/graphql 走 nginx）验证：
#   1) 商品列表 + 相似推荐（BFF → pg / bRPC recommendation）
#   2) 下单（BFF → order gRPC）  3) 模拟支付 → 订单 paid，时间线 created→paid
#   4) 客户隔离：Bob 看不到 Alice 的订单  5) 无身份 → UNAUTHENTICATED  6) 风控拒单 → RISK_REJECTED
#   7) 异步任务状态（outbox / inbox / jobs）
# =============================================================================
set -euo pipefail
G="${GRAPHQL_URL:-http://localhost:4000/graphql}"
ALICE=019abb00-0000-7000-8000-000000000001
BOB=019abb00-0000-7000-8000-000000000002
fail() { echo "FAIL: $*" >&2; exit 1; }
# gql <customer-id> <query> [variables-json]
gql() {
  python3 - "$1" "$2" "${3:-{\}}" "$G" <<'PY'
import json, sys, urllib.request
cid, q, v, url = sys.argv[1:5]
req = urllib.request.Request(url, json.dumps({"query": q, "variables": json.loads(v)}).encode(),
                             {"content-type": "application/json", "x-customer-id": cid})
print(urllib.request.urlopen(req, timeout=10).read().decode())
PY
}
jq_py() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

echo "1) products + similar"
r=$(gql "$ALICE" '{ products { sku available similar(limit: 2) { sku } } }')
[[ "$(jq_py 'len(d["data"]["products"])' <<<"$r")" -ge 5 ]] || fail "$r"
echo "   $(jq_py '[(p["sku"], [s["sku"] for s in p["similar"]]) for p in d["data"]["products"]][:2]' <<<"$r")"

echo "2) placeOrder"
r=$(gql "$ALICE" 'mutation($i: PlaceOrderInput!) { placeOrder(input: $i) { id status totalCents } }' \
  '{"i":{"items":[{"productId":"019abb00-0000-7000-8000-000000000101","quantity":1}],"shipToLon":121.47,"shipToLat":31.23}}')
oid=$(jq_py 'd["data"]["placeOrder"]["id"]' <<<"$r") || fail "$r"
echo "   $r"

echo "3) simulatePayment → paid"
gql "$ALICE" 'mutation($id: ID!) { simulatePayment(orderId: $id, succeed: true) { accepted httpStatus } }' "{\"id\":\"$oid\"}" >/dev/null
for _ in $(seq 1 30); do
  r=$(gql "$ALICE" 'query($id: ID!) { order(id: $id) { status timeline { fromStatus toStatus } } }' "{\"id\":\"$oid\"}")
  [[ "$(jq_py 'd["data"]["order"]["status"]' <<<"$r")" == "paid" ]] && break; sleep 0.3
done
[[ "$(jq_py 'd["data"]["order"]["status"]' <<<"$r")" == "paid" ]] || fail "$r"
echo "   $r"

echo "4) Bob 看不到 Alice 的订单（BFF 传 customer_id，order 服务校验归属）"
r=$(gql "$BOB" 'query($id: ID!) { order(id: $id) { id } myOrders(limit: 50) { id } }' "{\"id\":\"$oid\"}")
[[ "$(jq_py 'd["data"]["order"] is None and all(o["id"] != "'"$oid"'" for o in d["data"]["myOrders"])' <<<"$r")" == "True" ]] || fail "$r"

echo "5) 无身份 → UNAUTHENTICATED"
r=$(gql "" '{ myOrders { id } }')
[[ "$(jq_py 'd["errors"][0]["extensions"]["code"]' <<<"$r")" == "UNAUTHENTICATED" ]] || fail "$r"

echo "6) 风控拒单 → RISK_REJECTED"
r=$(gql "$BOB" 'mutation { placeOrder(input: {items: [{productId: "019abb00-0000-7000-8000-000000000103", quantity: 40}], shipToLon: 121.47, shipToLat: 31.23}) { id } }')
[[ "$(jq_py 'd["errors"][0]["extensions"]["code"]' <<<"$r")" == "RISK_REJECTED" ]] || fail "$r"

echo "7) taskStatus"
r=$(gql "$ALICE" '{ taskStatus { outbox { source status messages } inbox { consumer eventType total } jobs { jobName status } } }')
echo "   outbox: $(jq_py 'd["data"]["taskStatus"]["outbox"]' <<<"$r")"
echo "GRAPHQL SMOKE OK  order_id=$oid"
