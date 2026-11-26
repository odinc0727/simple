#!/usr/bin/env bash
# =============================================================================
# dlq.sh —— 死信队列（<queue>.dlq）排查 / 重放 / 清理（RabbitMQ 管理 HTTP API）
#
# 用法：
#   scripts/dlq.sh list                    列出所有队列的消息数 / 消费者数
#   scripts/dlq.sh peek  <dlq> [n]         查看前 n 条（默认 5），不移除（reject_requeue_true）
#   scripts/dlq.sh replay <dlq> [n]        取出 n 条（默认全部），经默认交换机直接投回原队列
#                                          （x-first-death-queue），只影响该消费者；保留 message_id / 业务 headers
#   scripts/dlq.sh purge <dlq>             清空死信队列（不可恢复！先 peek / 备份）
#
# 环境变量：RABBITMQ_API（默认 http://localhost:15672/api）、RABBITMQ_USER / RABBITMQ_PASSWORD
#   （未设置时读取 deploy/compose/.env，与 smoke.sh 相同；K8S 用 k8s-secrets.sh 写入 Secret 的同一份值）
#   K8S：kubectl -n simple port-forward svc/rabbitmq 15672:15672 后同样使用。
#
# 安全性：replay 先把取出的消息写入 diagnostics/out/dlq-<queue>-<ts>.json 备份，再逐条发布；
#   发布失败的消息仍在备份文件里，可人工补发。修复消费者 bug 之前不要 replay，否则会再次进入 DLQ。
#
# 文档：
#   管理 API：     https://www.rabbitmq.com/docs/http-api-reference
#   死信 x-death： https://www.rabbitmq.com/docs/dlx#effects
#   投递次数上限： https://www.rabbitmq.com/docs/quorum-queues#poison-message-handling
# =============================================================================
set -euo pipefail
API=${RABBITMQ_API:-http://localhost:15672/api}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# 环境变量优先，否则取 .env 中的值；仓库不再有默认密码
envval() { local v="${!1:-}"; [[ -n "$v" ]] && { echo "$v"; return; }; sed -n "s/^$1=//p" "$ROOT/deploy/compose/.env" 2>/dev/null; }
RMQ_USER="$(envval RABBITMQ_USER)"; RMQ_PASS="$(envval RABBITMQ_PASSWORD)"
[[ -n "$RMQ_USER" && -n "$RMQ_PASS" ]] || { echo "需要 RABBITMQ_USER / RABBITMQ_PASSWORD（环境变量或 deploy/compose/.env，见 docs/secrets.md）" >&2; exit 2; }
AUTH="$RMQ_USER:$RMQ_PASS"
cmd=${1:-list}; q=${2:-}; n=${3:-}

api() { curl -fsS -u "$AUTH" -H 'content-type: application/json' "$@"; }
need_q() { [[ -n $q ]] || { echo "usage: $0 $cmd <queue> [n]" >&2; exit 2; }; }

case $cmd in
list)
  api "$API/queues/%2F" | python3 -c '
import json,sys
print("%-40s %8s %9s" % ("queue", "messages", "consumers"))
for q in json.load(sys.stdin):
    print("%-40s %8s %9s" % (q["name"], q.get("messages", 0), q.get("consumers", 0)))'
  ;;
peek)
  need_q
  api -X POST "$API/queues/%2F/$q/get" -d "{\"count\":${n:-5},\"ackmode\":\"reject_requeue_true\",\"encoding\":\"auto\",\"truncate\":2000}" |
  python3 -c '
import json,sys
for m in json.load(sys.stdin):
    p=m["properties"]; h=p.get("headers",{}) or {}
    death=(h.get("x-death") or [{}])[0]
    print("---")
    print("message_id :", p.get("message_id"), " type:", p.get("type"))
    print("routing_key:", m["routing_key"], " original:", death.get("routing-keys"))
    print("dead reason:", h.get("x-first-death-reason"), " from queue:", h.get("x-first-death-queue"), " count:", death.get("count"))
    print("payload    :", m["payload"][:300])'
  ;;
replay)
  need_q
  mkdir -p "$ROOT/diagnostics/out"
  backup="$ROOT/diagnostics/out/dlq-$q-$(date +%Y%m%d-%H%M%S).json"
  count=${n:-$(api "$API/queues/%2F/$q" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("messages",0))')}
  [[ $count -gt 0 ]] || { echo "$q is empty"; exit 0; }
  # ack_requeue_false：取出即从 DLQ 移除，所以先落盘备份
  api -X POST "$API/queues/%2F/$q/get" -d "{\"count\":$count,\"ackmode\":\"ack_requeue_false\",\"encoding\":\"auto\"}" > "$backup"
  echo "backup: $backup"
  python3 - "$backup" "$API" "$AUTH" <<'PY'
import base64, json, sys, urllib.request
backup, api, auth = sys.argv[1:4]
hdr = {"content-type": "application/json",
       "authorization": "Basic " + base64.b64encode(auth.encode()).decode()}
ok = 0
for m in json.load(open(backup)):
    p = dict(m["properties"]); h = dict(p.get("headers") or {})
    # 投回死信来源队列（默认交换机 routing key = 队列名），不重新扇出给其他已成功处理的消费者
    rk = h.get("x-first-death-queue") or sys.exit(f"message {p.get('message_id')} has no x-first-death-queue")
    for k in [k for k in h if k.startswith("x-")]:   # 去掉死信 / 投递计数相关头，重放视为全新投递
        h.pop(k)
    h["replayed-from"] = backup.rsplit("/", 1)[-1]  # 便于在消费者日志 / 链路中识别重放消息
    p["headers"] = h
    body = {"routing_key": rk, "payload": m["payload"], "payload_encoding": m["payload_encoding"], "properties": p}
    req = urllib.request.Request(f"{api}/exchanges/%2F/amq.default/publish", json.dumps(body).encode(), hdr)
    routed = json.load(urllib.request.urlopen(req)).get("routed")
    print(f"replayed message_id={p.get('message_id')} queue={rk} routed={routed}")
    ok += bool(routed)
print(f"replayed {ok} message(s)")
PY
  ;;
purge)
  need_q
  api -X DELETE "$API/queues/%2F/$q/contents" && echo "purged $q"
  ;;
*) echo "usage: $0 list|peek|replay|purge [queue] [n]" >&2; exit 2 ;;
esac
