# shellcheck shell=bash
# =============================================================================
# compose 高可用拓扑下“找到正确的容器去执行命令”的公共函数（被 smoke.sh / db-check.sh / pg-backup.sh / reconcile.sh / seed-load.sh / seed-restock.sh source）
#
# 背景：PostgreSQL、RabbitMQ、Kafka、Redis 都是多节点，没有固定名为 postgres / rabbitmq / kafka 的容器了
#   （postgres、rabbitmq 只是 HAProxy 的网络别名）。主库会随故障切换在 pg-0/1/2 之间移动，
#   所以每次调用时实时查询：
#     pg_leader     Patroni REST GET /primary 返回 200 的节点 https://patroni.readthedocs.io/en/latest/rest_api.html#health-check-endpoints
#     rmq_node      第一个 rabbitmq-diagnostics check_running 成功的节点
#     kafka_node    第一个能响应 kafka-broker-api-versions 的节点
#     redis_node    第一个 PING 通的节点（集群命令在任一节点上执行即可）
# 探测用的 exec 一律 </dev/null：否则它们会读走调用方的标准输入（例如 pg_exec pg_restore < 备份文件）。
# 用法：ROOT=<仓库根> source scripts/lib/compose-ha.sh；然后 pg_exec psql -U postgres -d simple -c '…'
# =============================================================================
HA_C=(docker compose -f "$ROOT/deploy/compose/compose.yaml" --env-file "$ROOT/deploy/compose/.env")

pg_leader() {
  local n
  for n in pg-0 pg-1 pg-2; do
    "${HA_C[@]}" exec -T "$n" curl -fs -o /dev/null http://localhost:8008/primary </dev/null 2>/dev/null && { echo "$n"; return 0; }
  done
  echo "no Patroni leader found" >&2; return 1
}
# 在当前主库容器内执行（本地 unix socket，pg_hba local trust → 不需要密码）
pg_exec() { local n; n="$(pg_leader)" || return 1; "${HA_C[@]}" exec -T "$n" "$@"; }

rmq_node() {
  local n
  for n in rabbitmq-0 rabbitmq-1 rabbitmq-2; do
    "${HA_C[@]}" exec -T "$n" rabbitmq-diagnostics -q check_running </dev/null >/dev/null 2>&1 && { echo "$n"; return 0; }
  done
  echo "no running RabbitMQ node" >&2; return 1
}
rmq_exec() { local n; n="$(rmq_node)" || return 1; "${HA_C[@]}" exec -T "$n" "$@"; }

kafka_node() {
  local n
  for n in kafka-1 kafka-2 kafka-3; do
    "${HA_C[@]}" exec -T "$n" /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092 </dev/null >/dev/null 2>&1 \
      && { echo "$n"; return 0; }
  done
  echo "no reachable Kafka broker" >&2; return 1
}
kafka_exec() { local n; n="$(kafka_node)" || return 1; "${HA_C[@]}" exec -T "$n" "$@"; }

redis_node() {
  local n
  for n in redis-0 redis-1 redis-2 redis-3 redis-4 redis-5; do
    "${HA_C[@]}" exec -T "$n" sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli ping' </dev/null 2>/dev/null | grep -q PONG && { echo "$n"; return 0; }
  done
  echo "no reachable Redis node" >&2; return 1
}
# redis_cli <args…>：在任一存活节点上以集群密码执行 redis-cli
redis_cli() {
  local n; n="$(redis_node)" || return 1
  "${HA_C[@]}" exec -T "$n" sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" exec redis-cli "$@"' redis-cli "$@"
}
