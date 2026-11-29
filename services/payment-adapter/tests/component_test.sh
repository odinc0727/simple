#!/usr/bin/env bash
# =============================================================================
# payment-adapter 黑盒组件测试：在 Dockerfile 的 test 阶段启动刚编译出的二进制，不依赖数据库 / RabbitMQ：
#   - 缺少 PAYMENT_HMAC_SECRET 时拒绝启动（fail fast，防止空密钥被伪造回调）
#   - 验签失败 → 401；报文非法 → 400；验签通过但数据库不可达 → 503（渠道会重试，配合幂等实现恰好一次生效）
#   - /healthz 存活、/readyz 在依赖不可用时 503、/metrics 计数正确
# 签名算法与渠道约定一致：hex(HMAC-SHA256(secret, body))，用 openssl 计算
#   https://docs.openssl.org/3.0/man1/openssl-mac/
# 用法：tests/component_test.sh <二进制路径>（services/payment-adapter/ci.sh test 经 docker build --target test 调用）
# =============================================================================
set -euo pipefail
export OTEL_SDK_DISABLED=true
BIN="$1"; PORT=18098; SECRET=test-secret
pass=0
ok()   { echo "PASS $*"; pass=$((pass + 1)); }
fail() { echo "FAIL $*"; cat /tmp/svc.log 2>/dev/null | tail -5; exit 1; }

if PAYMENT_HMAC_SECRET="" HTTP_PORT=$PORT "$BIN" >/tmp/svc.log 2>&1; then fail "空密钥竟然启动成功"; else ok "空密钥拒绝启动"; fi

# 数据库与 RabbitMQ 都指向没人监听的端口
PAYMENT_HMAC_SECRET=$SECRET HTTP_PORT=$PORT AMQP_HOST=127.0.0.1 AMQP_PORT=1 \
  DATABASE_URL="postgresql://payment_svc@127.0.0.1:1/simple?connect_timeout=1" "$BIN" >/tmp/svc.log 2>&1 &
PID=$!; trap 'kill $PID 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null && break; sleep 0.1; done
curl -sf "http://127.0.0.1:$PORT/healthz" >/dev/null && ok "/healthz" || fail "/healthz"

code() { curl -s -o /tmp/body -w '%{http_code}' "$@"; }
[[ "$(code "http://127.0.0.1:$PORT/readyz")" == 503 ]] && grep -q '"postgres":"down"' /tmp/body && ok "/readyz 依赖不可用 → 503" || fail "/readyz $(cat /tmp/body)"

post() { # body signature
  code -X POST -H 'content-type: application/json' -H "x-signature: $2" --data-binary "$1" "http://127.0.0.1:$PORT/v1/payments/callback"; }
sign() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$SECRET" -r | cut -d' ' -f1; }

body='{"order_id":"019abb00-0000-7000-8000-00000000aaaa","amount_cents":100,"status":"succeeded","provider_txn_id":"t1"}'
[[ "$(post "$body" deadbeef)" == 401 ]] && ok "错误签名 → 401" || fail "错误签名 $(cat /tmp/body)"
bad='{"order_id":"x","status":"paid"}'
[[ "$(post "$bad" "$(sign "$bad")")" == 400 ]] && ok "非法报文 → 400" || fail "非法报文 $(cat /tmp/body)"
[[ "$(post "$body" "$(sign "$body")")" == 503 ]] && ok "数据库不可达 → 503" || fail "数据库不可达 $(cat /tmp/body)"

m=$(curl -sf "http://127.0.0.1:$PORT/metrics")
grep -q 'payment_callbacks_total{result="received"} 3' <<<"$m" && ok "received=3" || fail "received 计数：$m"
grep -q 'payment_callbacks_total{result="bad_signature"} 1' <<<"$m" && ok "bad_signature=1" || fail "bad_signature 计数"
grep -q 'payment_callbacks_total{result="bad_request"} 1' <<<"$m" && ok "bad_request=1" || fail "bad_request 计数"
grep -q 'payment_callbacks_total{result="db_error"} 1' <<<"$m" && ok "db_error=1" || fail "db_error 计数"
echo "payment-adapter component tests: $pass passed"
