#!/usr/bin/env bash
# =============================================================================
# 告警演练：真实制造故障，验证告警 firing 与 resolved 两种通知都送达 alert-sink
#   用法：e2e/drills/alerts-drill.sh compose [场景...]     # 需 scripts/compose-up.sh --profile obs 已启动
#         e2e/drills/alerts-drill.sh k8s     [场景...]     # 需 scripts/k8s-up.sh 已部署（kind 集群 simple）
#   场景（默认全部，按顺序执行）：
#     down   停掉 risk 服务        → compose: ServiceDown            K8S: KubeDeploymentScaledToZero
#     dlq    注入一条毒消息        → DeadLetterQueueNotEmpty（消费者重试 5 次后进 <queue>.dlq），清空 DLQ 后恢复
#     lag    停掉 analytics 并下单 → KafkaConsumerLagHigh，恢复 analytics 追平后 resolved
#   每个场景：制造故障 → 等待 startsAt 晚于注入时刻的 firing → 修复 → 等待同一告警（指纹 + startsAt 相同）的 resolved。
#   打印每步耗时；任一步超时即失败退出（并尽量恢复现场）。
# 链路：Prometheus 规则 → Alertmanager（group_wait 10s / group_interval 30s，send_resolved）→ webhook → alert-sink
#   Alertmanager webhook：https://prometheus.io/docs/alerting/latest/configuration/#webhook_config
#   RabbitMQ 管理 API 发布 / 清空：https://www.rabbitmq.com/docs/http-api-reference
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
mode=${1:?usage: $0 compose|k8s [down] [dlq] [lag]}; shift
scenarios=("$@"); ((${#scenarios[@]})) || scenarios=(down dlq lag)
envval() { local v="${!1:-}"; [[ -n "$v" ]] && { echo "$v"; return; }; sed -n "s/^$1=//p" "$ROOT/deploy/compose/.env"; }
RMQ_AUTH="$(envval RABBITMQ_USER):$(envval RABBITMQ_PASSWORD)"
C=(docker compose -f "$ROOT/deploy/compose/compose.yaml")
K=(kubectl --context kind-simple)
pids=()
cleanup() { for p in "${pids[@]+"${pids[@]}"}"; do kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

pf() {  # 后台 port-forward 并等待端口可用：pf <ns> <target> <local>:<remote>
  "${K[@]}" -n "$1" port-forward "$2" "$3" >/dev/null 2>&1 & pids+=($!)
  for _ in $(seq 50); do curl -s -o /dev/null "localhost:${3%%:*}" && return; sleep 0.2; done
  echo "port-forward $2 失败" >&2; exit 1
}

case $mode in
  compose)
    SINK=http://localhost:9096; RMQ_API=http://localhost:15672/api; ORDER_URL=http://order:8080
    stop_risk()  { "${C[@]}" stop risk >/dev/null; };            start_risk() { "${C[@]}" start risk >/dev/null; }
    stop_analytics() { "${C[@]}" stop analytics >/dev/null; };   start_analytics() { "${C[@]}" start analytics >/dev/null; }
    DOWN_ALERT=ServiceDown
    load() { "${C[@]}" --profile load run --rm -e RATE=20 -e DURATION=10s -e BASE_URL="$ORDER_URL" k6 run --quiet /scripts/order.js >/dev/null; }
    ;;
  k8s)
    pf monitoring svc/alert-sink 19096:8080; pf simple svc/rabbitmq 25672:15672; pf simple deploy/order 18081:8080
    SINK=http://localhost:19096; RMQ_API=http://localhost:25672/api
    stop_risk()  { "${C2[@]}" scale deploy/risk --replicas=0 >/dev/null; }
    start_risk() { "${C2[@]}" scale deploy/risk --replicas=1 >/dev/null && "${C2[@]}" rollout status deploy/risk --timeout=120s >/dev/null; }
    stop_analytics()  { "${C2[@]}" scale deploy/analytics --replicas=0 >/dev/null; }
    start_analytics() { "${C2[@]}" scale deploy/analytics --replicas=1 >/dev/null && "${C2[@]}" rollout status deploy/analytics --timeout=120s >/dev/null; }
    C2=("${K[@]}" -n simple)
    DOWN_ALERT=KubeDeploymentScaledToZero
    # 本机 k6 容器经 port-forward 直连 order（不经 APISIX 限流）
    load() { docker run --rm --network host -v "$ROOT/e2e/loadtest":/scripts:ro grafana/k6:2.4.0 run --quiet \
               -e RATE=20 -e DURATION=10s -e BASE_URL=http://localhost:18081 /scripts/order.js >/dev/null; }
    ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac

t0=$(date +%s)
ts() { printf '[+%4ss]' $(( $(date +%s) - t0 )); }
# 在 alert-sink 收到的通知中查找：firing 要求 startsAt 不早于故障注入时刻（排除历史事件）；
# resolved 要求与刚才那条 firing 的指纹（fingerprint）和 startsAt 相同 —— 证明是“同一次告警”的恢复
find() {  # find <alertname> <status> <since-iso | fingerprint@startsAt>
  curl -fsS "$SINK/alerts?alertname=$1&status=$2" | python3 -c '
import json,sys
evs=json.load(sys.stdin); key=sys.argv[1]
if "@" in key:
    fp,st=key.split("@",1); m=[e for e in evs if e["fingerprint"]==fp and e["startsAt"]==st]
else:
    m=[e for e in evs if e["startsAt"]>=key]
if m:
    e=m[-1]
    keep={k:v for k,v in e["labels"].items() if k in ("severity","service","app","namespace","deployment","queue","consumergroup","topic")}
    print(e["fingerprint"]+"@"+e["startsAt"])
    print("     %-8s %s %s startsAt=%s endsAt=%s" % (e["status"], e["alertname"], keep, e["startsAt"], e["endsAt"]))
    print("     summary: %s" % e["summary"])' "$3"
}
KEY=""
wait_for() {  # wait_for <alertname> <firing|resolved> <since-iso | fingerprint@startsAt> <超时秒>；firing 时把匹配键存入 KEY
  local start out; start=$(date +%s)
  until out=$(find "$1" "$2" "$3") && [[ -n "$out" ]]; do
    (( $(date +%s) - start > $4 )) && { echo "$(ts) TIMEOUT 等待 $1 $2 超过 $4s" >&2; return 1; }
    sleep 3
  done
  echo "$(ts) 收到 $1 $2（等待 $(( $(date +%s) - start ))s）"; tail -n +2 <<<"$out"
  KEY=$(head -1 <<<"$out")
}
now_iso() { date -u +%Y-%m-%dT%H:%M:%S; }
rmq() { curl -fsS -u "$RMQ_AUTH" -H 'content-type: application/json' "$@"; }
dlq_counts() { rmq "$RMQ_API/queues/%2F?columns=name,messages" | python3 -c '
import json,sys
for q in json.load(sys.stdin):
    if q["name"].endswith(".dlq") and q.get("messages",0): print(q["name"], q["messages"])'; }

for s in "${scenarios[@]}"; do
  case $s in
  down)
    echo "== down：停掉 risk → $DOWN_ALERT"
    since=$(now_iso); stop_risk; echo "$(ts) risk 已停止"
    wait_for "$DOWN_ALERT" firing "$since" 240 || { start_risk; exit 1; }
    start_risk; echo "$(ts) risk 已恢复"
    wait_for "$DOWN_ALERT" resolved "$KEY" 240
    ;;
  dlq)
    echo "== dlq：注入毒消息 → DeadLetterQueueNotEmpty"
    pre=$(dlq_counts)
    [[ -z "$pre" ]] || { echo "DLQ 非空，为避免误删先处理：$pre" >&2; exit 1; }
    since=$(now_iso)
    id="drill-poison-$(date +%s)"
    rmq -X POST "$RMQ_API/exchanges/%2F/simple.events/publish" -d "$(printf '{"properties":{"message_id":"%s","type":"order.created","content_type":"application/json"},"routing_key":"order.created","payload":"{not json","payload_encoding":"string"}' "$id")" >/dev/null
    echo "$(ts) 已发布 $id（routing key order.created，非法 JSON）"
    wait_for DeadLetterQueueNotEmpty firing "$since" 300
    echo "     DLQ：$(dlq_counts | tr '\n' ' ')"
    for q in $(dlq_counts | awk '{print $1}'); do rmq -X DELETE "$RMQ_API/queues/%2F/$q/contents" >/dev/null; done
    echo "$(ts) 已清空 DLQ（演练消息，无业务价值）"
    wait_for DeadLetterQueueNotEmpty resolved "$KEY" 240
    ;;
  lag)
    echo "== lag：停掉 analytics 并下单 → KafkaConsumerLagHigh"
    since=$(now_iso); stop_analytics; echo "$(ts) analytics 已停止"
    load; echo "$(ts) 已下单约 200 笔（k6 20 rps × 10s）"
    wait_for KafkaConsumerLagHigh firing "$since" 300 || { start_analytics; exit 1; }
    start_analytics; echo "$(ts) analytics 已恢复"
    wait_for KafkaConsumerLagHigh resolved "$KEY" 300
    ;;
  *) echo "unknown scenario $s" >&2; exit 2 ;;
  esac
done
echo; echo "ALERTS DRILL OK ($mode: ${scenarios[*]})"
