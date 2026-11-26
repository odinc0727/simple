#!/usr/bin/env bash
# =============================================================================
# Redis Cluster 节点启动脚本（compose 与 K8S 共用；K8S 经 ConfigMap redis-scripts 挂载）
#
# 为什么不直接 exec redis-server：节点重启后容器 / Pod 的 IP 会变，而集群总线（16379）上的节点互相按 IP 通信，
#   nodes.conf 里记的是对方旧 IP。只有一个节点换 IP 时，它主动连其它节点、对方会更新它的地址；
#   但如果多个节点同时重启（compose down/up、K8S 节点重建），大家记的都是彼此的旧 IP，集群会分裂成
#   “noaddr / disconnected”，主节点宕机时也凑不够多数票完成故障转移。
#   2026-11-26 compose 演练实测：全部重启后 redis-5 变为 noaddr，随后杀掉 redis-0 时其副本 70s 未被提升。
# 处理：已加入过集群（nodes.conf 中不止自己一个节点）的节点，启动后按主机名解析所有对等节点的当前 IP 并执行
#   CLUSTER MEET；对方收到后用节点 ID 匹配到已知节点并更新地址。全新节点（尚未组建集群）不做 MEET，
#   以免 redis-cli --cluster create 因“节点非空”而拒绝。
#   CLUSTER MEET：https://redis.io/docs/latest/commands/cluster-meet/
#
# 参数（环境变量）：REDIS_PASSWORD；REDIS_PEERS 空格分隔的对等节点主机名；REDIS_ANNOUNCE_HOSTNAME 本节点对外主机名
# =============================================================================
set -euo pipefail
: "${REDIS_PASSWORD:?}" "${REDIS_PEERS:?}" "${REDIS_ANNOUNCE_HOSTNAME:?}"

known_nodes=0
[[ -s /data/nodes.conf ]] && known_nodes=$(grep -c . /data/nodes.conf || true)

redis-server --port 6379 --cluster-enabled yes --cluster-config-file /data/nodes.conf \
  --cluster-node-timeout 5000 \
  --cluster-announce-hostname "$REDIS_ANNOUNCE_HOSTNAME" --cluster-preferred-endpoint-type hostname \
  --cluster-bus-port-protected-mode no \
  --requirepass "$REDIS_PASSWORD" --masterauth "$REDIS_PASSWORD" \
  --maxmemory 64mb --maxmemory-policy volatile-lru --appendonly yes --save "" &
pid=$!
trap 'kill -TERM "$pid"; wait "$pid"; exit $?' TERM INT

if (( known_nodes > 2 )); then   # nodes.conf：自己一行 + vars 行 + 其它节点
  export REDISCLI_AUTH="$REDIS_PASSWORD"
  for _ in $(seq 1 30); do redis-cli ping 2>/dev/null | grep -q PONG && break; sleep 1; done
  for peer in $REDIS_PEERS; do
    [[ "$peer" == "$REDIS_ANNOUNCE_HOSTNAME" ]] && continue
    ip=$(getent hosts "$peer" | awk '{print $1; exit}') || true
    [[ -n "${ip:-}" ]] && redis-cli cluster meet "$ip" 6379 >/dev/null 2>&1 && echo "re-met $peer ($ip)"
  done
fi
wait "$pid"
