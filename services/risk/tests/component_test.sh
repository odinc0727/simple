#!/usr/bin/env bash
# =============================================================================
# risk 黑盒组件测试：在 Dockerfile 的 test 阶段启动刚编译出的二进制（不依赖任何其他服务），
# 经 bRPC 内置的 HTTP+JSON 协议调用 RPC（与 gRPC 同一个端口、同一个实现，JSON 自动映射到 protobuf），断言业务结果。
#   bRPC HTTP/JSON：https://github.com/apache/brpc/blob/master/docs/cn/http_service.md
#   用法：tests/component_test.sh <二进制路径>（services/risk/ci.sh test 经 docker build --target test 调用）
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
start --velocity_limit=3
R=simple.risk.v1.RiskService/Assess
expect "小额放行"         200 $R '{"customer_id":"a","total_cents":1000,"total_quantity":1,"ship_to_lon":121.47,"ship_to_lat":31.23}' 'DECISION_APPROVE|"decision":1'
expect "大额人工复核"     200 $R '{"customer_id":"b","total_cents":500000,"total_quantity":1,"ship_to_lon":121.47,"ship_to_lat":31.23}' 'DECISION_REVIEW|"decision":2'
expect "超大额拒绝"       200 $R '{"customer_id":"c","total_cents":5000000,"total_quantity":1,"ship_to_lon":121.47,"ship_to_lat":31.23}' 'DECISION_REJECT|"decision":3'
expect "非法坐标拒绝"     200 $R '{"customer_id":"d","total_cents":1,"total_quantity":1,"ship_to_lon":181,"ship_to_lat":0}' 'BAD_COORDINATE'
for _ in 1 2 3; do call $R '{"customer_id":"v","total_cents":1,"total_quantity":1,"ship_to_lon":0,"ship_to_lat":0}' >/dev/null; done
expect "60 秒内超频命中"  200 $R '{"customer_id":"v","total_cents":1,"total_quantity":1,"ship_to_lon":0,"ship_to_lat":0}' 'VELOCITY'
expect "缺 customer_id"   400 $R '{"total_cents":1}'
echo "risk component tests: $pass passed"
