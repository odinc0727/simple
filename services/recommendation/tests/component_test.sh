#!/usr/bin/env bash
# =============================================================================
# recommendation 黑盒组件测试：在 Dockerfile 的 test 阶段启动刚编译出的二进制（不依赖任何其他服务），
# 经 bRPC 内置的 HTTP+JSON 协议调用 RPC（与 gRPC 同一个端口、同一个实现，JSON 自动映射到 protobuf），断言业务结果。
#   bRPC HTTP/JSON：https://github.com/apache/brpc/blob/master/docs/cn/http_service.md
#   用法：tests/component_test.sh <二进制路径>（services/recommendation/ci.sh test 经 docker build --target test 调用）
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
# 数据库不可达（端口 1 无人监听）：进程照常启动、/health 正常，查询返回内部错误并把 recommendation_pg_up 置 0；
# 真实数据库上的结果由 e2e（e2e/smoke-graphql.sh 的 similar 字段）覆盖。
DATABASE_URL="postgresql://recommendation_svc@127.0.0.1:1/simple" start --pg_pool_size=1
R=simple.recommendation.v1.RecommendationService/Similar
expect "数据库不可达 → 内部错误" 500 $R '{"product_id":"019abb00-0000-7000-8000-000000000101","limit":3}'
curl -sf "http://127.0.0.1:$PORT/brpc_metrics" | grep -q '^recommendation_pg_up 0' && ok "pg_up=0" || fail "指标 recommendation_pg_up"
curl -sf "http://127.0.0.1:$PORT/brpc_metrics" | grep -q '^recommendation_errors_total 1' && ok "错误计数" || fail "指标 recommendation_errors_total"
echo "recommendation component tests: $pass passed"
