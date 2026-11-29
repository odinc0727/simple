#!/usr/bin/env bash
# =============================================================================
# 入口网关重试演练：让一个 APISIX Pod “拒绝新连接”，在持续负载下证明 Gateway API HTTPRoute 的 retry 真的在入口网关上生效
#   用法：e2e/drills/ingress-retry-drill.sh [RATE=200] [DURATION=60s]      （需要 kind 集群 simple，kubectl 上下文 kind-simple）
#
# 为什么这样注入故障：
#   deploy/k8s/gateway/ingress.yaml 的 HTTPRoute apisix 配了 retry: { attempts: 2 }，Istio 1.32 生成的
#   retryOn = connect-failure,refused-stream,unavailable,cancelled（不按 5xx、不按连接中途 reset 重试，非幂等的下单不会被重复执行）。
#   所以要触发它，必须让入口网关“连不上”某个 APISIX 端点，而不是让 APISIX 返回 5xx：
#     - 在该 Pod 的网络命名空间里加一张 nftables 表，对发往 15006（Istio sidecar 入站端口，入口网关的 mTLS 连接经 iptables/nft
#       重定向到这里）的“新建”TCP 连接回 RST → 入口网关看到的是 connection refused（connect-failure）；
#     - 已建立的连接先用 ss -K 关掉（在开始压测之前、没有在途请求时），迫使入口网关重新建连；
#     - Pod 仍然 Ready（kubelet 探针走 15020/15021，不受影响），端点不会被摘除，入口网关会继续把请求分给它，
#       每次都连接失败，再由重试换到另一个 APISIX 副本（Envoy 默认的 previous_hosts 重试主机谓词）。
#   观测：入口网关 Envoy 的 cluster.outbound|9080||apisix.gateway.svc.cluster.local 统计
#     upstream_rq_retry / upstream_rq_retry_success（压测前后差值，两个入口网关副本求和），以及 k6 的失败数。
#   Envoy 重试统计：https://www.envoyproxy.io/docs/envoy/latest/configuration/upstream/cluster_manager/cluster_stats
#   retryOn 取值：  https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/router_filter#x-envoy-retry-on
#   Gateway API 重试（GEP-1731）：https://gateway-api.sigs.k8s.io/geps/gep-1731/
#   nftables reject：https://wiki.nftables.org/wiki-nftables/index.php/Rejecting_traffic
# 负载：box 上用 grafana/k6 容器（--network host）打 http://127.0.0.1:18080/graphql 的 { __typename }，带 x-loadtest-key
#   （APISIX 免限流消费者，密钥从 Secret k6-loadtest 读取，不落盘）。只读请求，不写数据库。
# 结束（含 Ctrl-C / 失败）时一定会删掉注入的 nftables 表。
# =============================================================================
set -euo pipefail
#   对照组：NO_FAULT=1 e2e/drills/ingress-retry-drill.sh   （同样的负载，不注入故障）
RATE=${1:-200}
DURATION=${2:-60s}
K=(kubectl --context kind-simple)
CLUSTER_STAT='outbound|9080||apisix.gateway.svc.cluster.local'

retry_stats() {   # 输出 “retry retry_success retry_limit_exceeded”（所有入口网关副本求和）
  local r=0 s=0 l=0 p out
  for p in $("${K[@]}" -n gateway get pod -l gateway.networking.k8s.io/gateway-name=simple-ingress -o name); do
    out=$("${K[@]}" -n gateway exec "$p" -- pilot-agent request GET stats 2>/dev/null | grep -F "cluster.$CLUSTER_STAT")
    r=$((r + $(awk -F': ' '/\.upstream_rq_retry: /{print $2}' <<<"$out")))
    s=$((s + $(awk -F': ' '/\.upstream_rq_retry_success: /{print $2}' <<<"$out")))
    l=$((l + $(awk -F': ' '/\.upstream_rq_retry_limit_exceeded: /{print $2}' <<<"$out")))
  done
  echo "$r $s $l"
}

pod=$("${K[@]}" -n gateway get pod -l app=apisix -o jsonpath='{.items[0].metadata.name}')
node=$("${K[@]}" -n gateway get pod "$pod" -o jsonpath='{.spec.nodeName}')
sandbox=$(docker exec "$node" crictl pods --name "$pod" -q | head -1)
pid=$(docker exec "$node" crictl inspectp -o go-template --template '{{.info.pid}}' "$sandbox")
in_pod() { docker exec "$node" nsenter -t "$pid" -n "$@"; }
echo "fault target: $pod on $node (netns of pid $pid); other replicas: $("${K[@]}" -n gateway get pod -l app=apisix -o name | grep -v "$pod" | tr '\n' ' ')"

cleanup() { in_pod nft delete table inet simple-fault 2>/dev/null && echo "fault removed" || true; }
trap cleanup EXIT

read -r r0 s0 l0 < <(retry_stats)
if [[ "${NO_FAULT:-0}" == 1 ]]; then echo "control run: no fault injected"; else
in_pod nft add table inet simple-fault
in_pod nft add chain inet simple-fault input '{ type filter hook input priority 0; policy accept; }'
in_pod nft add rule inet simple-fault input tcp dport 15006 ct state new counter reject with tcp reset
# 关掉已建立的入站连接（此时没有压测流量），入口网关下一次请求必须新建连接
in_pod ss -K -tn state established '( sport = :15006 )' >/dev/null || true
sleep 2
fi

key=$("${K[@]}" -n simple get secret k6-loadtest -o jsonpath='{.data.LOADTEST_KEY}' | base64 -d)
script=$(mktemp); chmod 644 "$script"
cat > "$script" <<'JS'
import http from 'k6/http';
import { check } from 'k6';
export const options = {
  scenarios: { s: { executor: 'constant-arrival-rate', rate: Number(__ENV.RATE), timeUnit: '1s',
                    duration: __ENV.DURATION, preAllocatedVUs: 50, maxVUs: 200 } },
};
export default function () {
  const res = http.post('http://127.0.0.1:18080/graphql', '{"query":"{ __typename }"}',
    { headers: { 'Content-Type': 'application/json', 'x-loadtest-key': __ENV.KEY } });
  check(res, { '200': (r) => r.status === 200 });
}
JS
docker run --rm --network host -v "$script":/drill.js:ro -e KEY="$key" -e RATE="$RATE" -e DURATION="$DURATION" \
  grafana/k6:2.4.0 run --quiet /drill.js 2>&1 | grep -E 'checks_succeeded|checks_failed|http_req_failed|http_reqs|http_req_duration|dropped' || true
rm -f "$script"

[[ "${NO_FAULT:-0}" == 1 ]] || echo "rejected new connections on $pod: $(in_pod nft list chain inet simple-fault input | grep -o 'packets [0-9]*' | head -1)"
read -r r1 s1 l1 < <(retry_stats)
echo "ingress gateway → apisix: upstream_rq_retry +$((r1 - r0))  upstream_rq_retry_success +$((s1 - s0))  upstream_rq_retry_limit_exceeded +$((l1 - l0))"
