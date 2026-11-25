#!/usr/bin/env bash
# =============================================================================
# 链路追踪 / 日志关联验证：scripts/verify-tracing.sh
# =============================================================================
# 做法：自己生成一个 W3C traceparent（随机 trace-id），带着它调用 GraphQL placeOrder + simulatePayment；
#       BFF 的 HTTP 自动埋点会延续这个 trace，因此整条链路（BFF → order gRPC → pricing/risk/inventory →
#       outbox → RabbitMQ → inventory/notification 消费 → payment-adapter → order.paid）都落在同一个 trace-id 下。
#       然后查 Tempo（GET /api/traces/<id>）列出各服务的 span，再查 Loki 中带该 trace_id 的日志。
# 环境变量：
#   GRAPHQL_URL  默认 http://localhost:4000/graphql（k8s：http://localhost:18080/graphql 经 APISIX）
#   TEMPO_URL    默认 http://localhost:3200
#   LOKI_URL     默认 http://localhost:3100
#   EXPECT       逗号分隔的必须出现的 service.name（默认 bff,order,inventory,notification,pricing,promotion,risk,
#                recommendation,payment-adapter,analytics；k8s 未部署 Kafka/analytics 时去掉 analytics）
# 规范：W3C Trace Context https://www.w3.org/TR/trace-context/
#       Tempo API https://grafana.com/docs/tempo/latest/api_docs/
#       Loki API  https://grafana.com/docs/loki/latest/reference/loki-http-api/
# =============================================================================
set -euo pipefail
G="${GRAPHQL_URL:-http://localhost:4000/graphql}"
TEMPO="${TEMPO_URL:-http://localhost:3200}"
LOKI="${LOKI_URL:-http://localhost:3100}"
EXPECT="${EXPECT:-bff,order,inventory,notification,pricing,promotion,risk,recommendation,payment-adapter,analytics}"
ALICE=019abb00-0000-7000-8000-000000000001
TID=$(python3 -c 'import secrets;print(secrets.token_hex(16))')
SID=$(python3 -c 'import secrets;print(secrets.token_hex(8))')
TP="00-$TID-$SID-01"
fail() { echo "FAIL: $*" >&2; exit 1; }

gql() {
  python3 - "$1" "${2:-{\}}" "$G" "$TP" <<'PY'
import json, sys, urllib.request
q, v, url, tp = sys.argv[1:5]
req = urllib.request.Request(url, json.dumps({"query": q, "variables": json.loads(v)}).encode(),
    {"content-type": "application/json", "x-customer-id": "019abb00-0000-7000-8000-000000000001", "traceparent": tp})
print(urllib.request.urlopen(req, timeout=10).read().decode())
PY
}

echo "trace-id = $TID"
gql '{ products { sku similar(limit: 2) { sku } } }' >/dev/null   # BFF → recommendation(C++)
r=$(gql 'mutation($i: PlaceOrderInput!) { placeOrder(input: $i) { id status } }' \
  '{"i":{"items":[{"productId":"019abb00-0000-7000-8000-000000000105","quantity":1}],"shipToLon":121.47,"shipToLat":31.23}}')
oid=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["placeOrder"]["id"])' <<<"$r") || fail "$r"
echo "order    = $oid"
gql 'mutation($id: ID!) { simulatePayment(orderId: $id, succeed: true) { accepted } }' "{\"id\":\"$oid\"}" >/dev/null || true

echo "等待 span 批量导出…"
for _ in $(seq 1 30); do
  sleep 2
  out=$(curl -fsS "$TEMPO/api/traces/$TID" 2>/dev/null | python3 -c '
import json,sys,collections
d=json.load(sys.stdin); c=collections.Counter(); names=collections.defaultdict(set)
for b in d.get("batches") or d.get("resourceSpans") or []:
    svc=[a["value"].get("stringValue") for a in b["resource"]["attributes"] if a["key"]=="service.name"][0]
    for ss in b.get("scopeSpans") or b.get("instrumentationLibrarySpans") or []:
        for s in ss["spans"]:
            c[svc]+=1; names[svc].add(s["name"])
for k in sorted(c): print(f"{k}\t{c[k]}\t{sorted(names[k])[:6]}")
' 2>/dev/null || true)
  ok=1; for s in ${EXPECT//,/ }; do grep -q "^$s	" <<<"$out" || ok=0; done
  [[ $ok == 1 ]] && break
done
echo "Tempo：service  spans  示例 span 名"
echo "$out" | sed 's/^/   /'
for s in ${EXPECT//,/ }; do grep -q "^$s	" <<<"$out" || fail "Tempo 中缺少服务 $s 的 span"; done

if [[ "${SKIP_LOKI:-0}" != 1 ]]; then
  echo "Loki：带 trace_id=$TID 的日志"
  for _ in $(seq 1 15); do
    logs=$(curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query={service_namespace=\"simple\"} | trace_id=\"$TID\"" \
      --data-urlencode "since=10m" --data-urlencode limit=50 | python3 -c '
import json,sys,collections
d=json.load(sys.stdin)["data"]["result"]; c=collections.Counter()
for s in d: c[s["stream"].get("service_name","?")]+=len(s["values"])
print(" ".join(f"{k}={v}" for k,v in sorted(c.items())))')
    [[ -n "$logs" ]] && break; sleep 2
  done
  echo "   $logs"
  [[ -n "$logs" ]] || fail "Loki 中没有该 trace_id 的日志"
fi
echo "TRACING OK  trace_id=$TID"
