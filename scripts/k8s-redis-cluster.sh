#!/usr/bin/env bash
# =============================================================================
# 组建 K8S 中的 Redis Cluster（3 主 3 从），并保证每个主节点与它的副本在不同的 worker 上。幂等：已组建则直接退出。
#   scripts/k8s-up.sh 在 apply 清单之后调用；也可单独运行：scripts/k8s-redis-cluster.sh
#
# 为什么不用一个 Job 里的 redis-cli --cluster create --cluster-replicas 1：它只按 IP 避免主从同机，而 Pod IP 各不相同，
#   无法知道 Pod 在哪个 worker 上；一个 worker（kind 节点）宕机可能同时带走某个分片的主和从。
#   这里先用 kubectl 读出每个 Pod 的 nodeName：每个 worker 选一个 Pod 当主节点，副本指派给“下一个” worker 上的 Pod。
#   注意：Redis 故障转移后主从角色会变化，长期运行后可能再次出现同机主从（Redis 不会自动再平衡），
#   可用 CLUSTER FAILOVER 在副本上手动切回。https://redis.io/docs/latest/commands/cluster-failover/
# 文档：https://redis.io/docs/latest/operate/oss_and_stack/management/scaling/
# =============================================================================
set -euo pipefail
NS=simple
SVC=redis-headless.simple.svc.cluster.local
rcli() { kubectl -n "$NS" exec "$1" -c redis -- bash -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli "$@"' redis-cli "${@:2}"; }

kubectl -n "$NS" rollout status statefulset/redis --timeout=300s
if rcli redis-0 cluster info | grep -q '^cluster_state:ok' && \
   [[ "$(rcli redis-0 cluster info | sed -n 's/^cluster_known_nodes:\([0-9]*\).*/\1/p')" -ge 6 ]]; then
  echo "redis cluster already formed"; rcli redis-0 cluster nodes; exit 0
fi

# Pod → worker
declare -A first second
while read -r pod node; do
  if [[ -z "${first[$node]:-}" ]]; then first[$node]=$pod; else second[$node]=$pod; fi
done < <(kubectl -n "$NS" get pods -l app=redis -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' | sort)
nodes=("${!first[@]}")
[[ ${#nodes[@]} -ge 3 ]] || { echo "need redis pods on >= 3 workers, got: ${nodes[*]}" >&2; exit 1; }
masters=(); replicas=()
for i in 0 1 2; do
  masters+=("${first[${nodes[$i]}]}")
  replicas+=("${second[${nodes[$(((i + 1) % 3))]}]:?worker ${nodes[$(((i + 1) % 3))]} has only one redis pod}")
done
echo "masters:  ${masters[*]}  (workers ${nodes[*]:0:3})"
echo "replicas: ${replicas[*]}  (replica i on the worker after master i)"

rcli redis-0 --cluster create "${masters[0]}.$SVC:6379" "${masters[1]}.$SVC:6379" "${masters[2]}.$SVC:6379" --cluster-yes
for i in 0 1 2; do
  mid=$(rcli "${masters[$i]}" cluster myid | tr -d '\r')
  rcli redis-0 --cluster add-node "${replicas[$i]}.$SVC:6379" "${masters[$i]}.$SVC:6379" \
    --cluster-slave --cluster-master-id "$mid"
done
for _ in $(seq 1 60); do
  if rcli redis-0 cluster info | grep -q '^cluster_state:ok' && \
     [[ "$(rcli redis-0 cluster nodes | grep -c slave)" -eq 3 ]]; then
    echo "redis cluster ok"; rcli redis-0 cluster nodes; exit 0
  fi
  sleep 2
done
echo "redis cluster did not converge" >&2; rcli redis-0 cluster nodes >&2; exit 1
