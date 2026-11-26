#!/usr/bin/env bash
# =============================================================================
# 从 deploy/compose/.env（scripts/gen-secrets.py 生成）创建 / 更新 kind 集群中的 Secret
#   用法：scripts/k8s-secrets.sh [kube-context]      （默认 kind-simple；k8s-up.sh 会自动调用）
# 每个命名空间只放它需要的键（最小权限）：
#   simple         simple-secrets   全部数据库 / RabbitMQ / HMAC 密钥（应用用 secretKeyRef 按键引用）
#                  rabbitmq-users   20-users.json（RabbitMQ 用户定义，只含加盐哈希）
#                  k6-loadtest      LOADTEST_KEY（集群内 k6 Job）
#   simple         postgres-superuser  CloudNativePG 超级用户（basic-auth：username=postgres，password=POSTGRES_PASSWORD）
#   gateway        apisix-secrets   LOADTEST_KEY、REDIS_PASSWORD（APISIX 在 apisix.yaml 中以环境变量引用）
#   observability  grafana-admin    GRAFANA_ADMIN_PASSWORD
# 幂等：`kubectl create --dry-run=client -o yaml | kubectl apply`，值变化即更新（Pod 需重启才会读到新值）。
#   https://kubernetes.io/docs/tasks/configmap-secret/managing-secret-using-kubectl/
# 生产不要这样做（密钥会经过开发机）：见 docs/secrets.md 的 External Secrets Operator / Vault 方案。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTX="${1:-kind-simple}"
K=(kubectl --context "$CTX")
ENV_FILE="$ROOT/deploy/compose/.env"
USERS="$ROOT/deploy/compose/rabbitmq/users.local.json"
[[ -f "$ENV_FILE" && -f "$USERS" ]] || python3 "$ROOT/scripts/gen-secrets.py"
val() { sed -n "s/^$1=//p" "$ENV_FILE"; }

apply_secret() {  # apply_secret <namespace> <name> <kubectl create secret generic 参数...>
  local ns="$1" name="$2"; shift 2
  "${K[@]}" create namespace "$ns" --dry-run=client -o yaml | "${K[@]}" apply -f - >/dev/null
  "${K[@]}" -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml \
    | "${K[@]}" label --local -f - app.kubernetes.io/part-of=simple app.kubernetes.io/managed-by=k8s-secrets.sh -o yaml \
    | "${K[@]}" apply -f - >/dev/null
  echo "    secret $ns/$name"
}

apply_secret simple simple-secrets --from-env-file="$ENV_FILE"
apply_secret simple rabbitmq-users --from-file=20-users.json="$USERS"
# CloudNativePG 的超级用户密码（spec.superuserSecret）：必须是 kubernetes.io/basic-auth 类型、键 username / password
#   https://cloudnative-pg.io/documentation/1.30/postgresql_conf/#superuser-access   与 compose 的 POSTGRES_PASSWORD 同源
apply_secret simple postgres-superuser --type=kubernetes.io/basic-auth \
  --from-literal=username=postgres --from-literal=password="$(val POSTGRES_PASSWORD)"
apply_secret simple k6-loadtest --from-literal=LOADTEST_KEY="$(val LOADTEST_KEY)"
apply_secret gateway apisix-secrets --from-literal=LOADTEST_KEY="$(val LOADTEST_KEY)" \
  --from-literal=REDIS_PASSWORD="$(val REDIS_PASSWORD)"     # limit-count 的 redis-cluster 计数（apisix.yaml）
apply_secret observability grafana-admin --from-literal=GRAFANA_ADMIN_PASSWORD="$(val GRAFANA_ADMIN_PASSWORD)"
