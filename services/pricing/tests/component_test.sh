#!/usr/bin/env bash
# =============================================================================
# pricing 黑盒组件测试：在 Dockerfile 的 test 阶段启动刚编译出的二进制（不依赖任何其他服务），
# 经 bRPC 内置的 HTTP+JSON 协议调用 RPC（与 gRPC 同一个端口、同一个实现，JSON 自动映射到 protobuf），断言业务结果。
#   bRPC HTTP/JSON：https://github.com/apache/brpc/blob/master/docs/cn/http_service.md
#   用法：tests/component_test.sh <二进制路径>（services/pricing/ci.sh test 经 docker build --target test 调用）
# =============================================================================
set -euo pipefail
BIN="$1"; PORT=18099
pass=0
ok()   { echo "PASS $*"; pass=$((pass + 1)); }
fail() { echo "FAIL $*"; exit 1; }
call() { curl -s -o /tmp/body -w "%{http_code}" -H "content-type: application/json" "http://127.0.0.1:$PORT/$1" -d "$2"; }
expect() { # 名称 期望HTTP码 RPC路径 请求JSON 需要出现在响应里的扩展正则
  local code; code=$(call "$3" "$4")
  [[ "$code" == "$2" ]] || fail "$1: HTTP $code（期望 $2）body=$(cat /tmp/body)"
  [[ -z "${5:-}" ]] || grep -Eq "$5" /tmp/body || fail "$1: 响应不含 /$5/：$(cat /tmp/body)"
  ok "$1"
}
start() {
  "$BIN" --port=$PORT "$@" >/tmp/svc.log 2>&1 & PID=$!
  trap 'kill $PID 2>/dev/null || true' EXIT
  for _ in $(seq 1 50); do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && return; sleep 0.1; done
  cat /tmp/svc.log; fail "服务 50×100ms 内没有就绪"
}
# promotion 指向一个没人监听的端口：验证超时/连接失败时降级为“无优惠”，主流程不受影响
start --promotion_addr=127.0.0.1:1 --promotion_timeout_ms=50
R=simple.pricing.v1.PricingService/Quote
expect "小计 = 单价 × 数量之和" 200 $R '{"customer_id":"c1","items":[{"product_id":"p1","quantity":2,"unit_price_cents":39900},{"product_id":"p2","quantity":1,"unit_price_cents":100}]}' '"subtotal_cents":79900[,}]'
expect "promotion 不可用 → 降级" 200 $R '{"customer_id":"c1","items":[{"product_id":"p1","quantity":1,"unit_price_cents":100}]}' '"promotion_degraded":true'
expect "降级时应付 = 原价"       200 $R '{"customer_id":"c1","items":[{"product_id":"p1","quantity":3,"unit_price_cents":100}]}' '"total_cents":300[,}]'
expect "空明细被拒绝"           400 $R '{"customer_id":"c1","items":[]}'
expect "非正数量被拒绝"         400 $R '{"customer_id":"c1","items":[{"product_id":"p1","quantity":0,"unit_price_cents":100}]}'
expect "溢出被拒绝"             400 $R '{"customer_id":"c1","items":[{"product_id":"p1","quantity":2147483647,"unit_price_cents":9223372036854775807}]}'
curl -sf "http://127.0.0.1:$PORT/brpc_metrics" | grep -q '^pricing_promotion_degraded_total [1-9]' && ok "降级计数指标" || fail "指标 pricing_promotion_degraded_total"
echo "pricing component tests: $pass passed"
