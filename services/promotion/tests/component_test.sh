#!/usr/bin/env bash
# =============================================================================
# promotion 黑盒组件测试：在 Dockerfile 的 test 阶段启动刚编译出的二进制（不依赖任何其他服务），
# 经 bRPC 内置的 HTTP+JSON 协议调用 RPC（与 gRPC 同一个端口、同一个实现，JSON 自动映射到 protobuf），断言业务结果。
#   bRPC HTTP/JSON：https://github.com/apache/brpc/blob/master/docs/cn/http_service.md
#   用法：tests/component_test.sh <二进制路径>（services/promotion/ci.sh test 经 docker build --target test 调用）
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
start
R=simple.promotion.v1.PromotionService/Apply
expect "无优惠"           200 $R '{"customer_id":"c1","subtotal_cents":1000,"total_quantity":1}' '"discount_cents":0|^\{\}$|^\{"applied_rules":\[\]\}$'
expect "满 500 减 50"     200 $R '{"customer_id":"c1","subtotal_cents":50000,"total_quantity":1}' '"discount_cents":5000[,}]'
expect "满减 + 3 件起"    200 $R '{"customer_id":"c1","subtotal_cents":60000,"total_quantity":3}' '"discount_cents":6000[,}]'
# VIP（种子客户 ...000000000001）：(60000 - 6000) × 5% = 2700，合计 8700
expect "VIP 95 折叠加"    200 $R '{"customer_id":"019abb00-0000-7000-8000-000000000001","subtotal_cents":60000,"total_quantity":3}' '"discount_cents":8700[,}]'
expect "优惠不超过原价"   200 $R '{"customer_id":"c1","subtotal_cents":500,"total_quantity":5}' '"discount_cents":500[,}]'
expect "负数金额被拒绝"   400 $R '{"customer_id":"c1","subtotal_cents":-1,"total_quantity":1}'
# 运行时故障注入（/flags 可在线修改，演练用）：fail_ratio=1 时全部失败
curl -sf "http://127.0.0.1:$PORT/flags/fail_ratio?setvalue=1" >/dev/null
expect "故障注入生效"     500 $R '{"customer_id":"c1","subtotal_cents":1000,"total_quantity":1}'
curl -sf "http://127.0.0.1:$PORT/brpc_metrics" | grep -q '^promotion_injected_failures_total 1' && ok "故障计数指标" || fail "指标 promotion_injected_failures_total"
echo "promotion component tests: $pass passed"
