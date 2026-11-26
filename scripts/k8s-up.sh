#!/usr/bin/env bash
# =============================================================================
# 在 kind 中部署整套系统：kind + Istio(istioctl) + Prometheus(Helm) + Strimzi(Helm) + 应用/策略/APISIX/Kafka(Kustomize)
#   用法：scripts/k8s-up.sh            （需要 docker、kind、kubectl、istioctl、helm、kustomize 在 PATH 中）
#   清理：kind delete cluster --name simple
# 镜像来自本地 compose 构建（docker compose -f deploy/compose/compose.yaml build），再 kind load 进节点。
#   C++ 服务依赖基础镜像：docker/brpc-base → docker/brpc-otel-base（见 README「快速开始」）
# 版本：kind v0.33.0 / kindest/node:v1.37.0 / Istio 1.32.0 / Helm 4.3.2 / Kustomize 5.8.3 /
#       prometheus-community/prometheus chart 30.0.1（Prometheus v3.16.0 / Alertmanager v0.35.1 / kube-state-metrics v2.20.0）/ APISIX 3.21.0 /
#       Strimzi 1.3.1（Kafka 4.3.2，KRaft）
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER=simple
K=(kubectl --context "kind-$CLUSTER")

# 只导入本地构建的镜像；公共镜像（rabbitmq、apisix、istio、prometheus、strimzi/kafka）由节点直接拉取。
# 原因：Docker containerd 镜像存储中的多架构公共镜像只含本机平台的层，kind load 时 ctr import 会报
#   "content digest ... not found"（https://github.com/kubernetes-sigs/kind/issues/3795）。
images=(
  simple/postgres:19-postgis3.7-pgvector0.8.7 simple/migrate:dev
  simple/promotion:dev simple/pricing:dev simple/risk:dev simple/recommendation:dev
  simple/inventory:dev simple/order:dev simple/notification:dev simple/payment-adapter:dev
  simple/analytics:dev simple/bff:dev simple/web:dev
)

echo "==> 1/7 构建迁移镜像"
docker build -q -f "$ROOT/db/migrate.Dockerfile" -t simple/migrate:dev "$ROOT" >/dev/null

echo "==> 2/7 创建 kind 集群"
kind get clusters | grep -qx "$CLUSTER" || kind create cluster --config "$ROOT/deploy/k8s/kind/cluster.yaml" --wait 120s

echo "==> 3/7 导入镜像（kind load docker-image）"
for img in "${images[@]}"; do
  kind load docker-image --name "$CLUSTER" "$img" >/dev/null
  echo "    loaded $img"
done

echo "==> 4/7 安装 Istio（istioctl）"
istioctl install --context "kind-$CLUSTER" -f "$ROOT/deploy/k8s/istio/istio-operator.yaml" -y

echo "==> 5/7 安装 Prometheus + Alertmanager + kube-state-metrics（Helm）"
# 先建 monitoring 命名空间中的告警规则 ConfigMap 与 alert-sink：chart 的 Prometheus Pod 挂载该 ConfigMap，缺失会卡在 ContainerCreating
kustomize build --load-restrictor LoadRestrictionsNone "$ROOT/deploy/k8s/monitoring" | "${K[@]}" apply -f -
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install prometheus prometheus-community/prometheus --kube-context "kind-$CLUSTER" \
  --namespace monitoring --create-namespace --version 30.0.1 -f "$ROOT/deploy/k8s/prometheus/values.yaml" --wait

echo "==> 6/7 安装 Strimzi Cluster Operator（Helm OCI chart，命名空间 kafka，只监视本命名空间）"
#   https://strimzi.io/docs/operators/latest/deploying#deploying-cluster-operator-helm-chart-str
#   chart 自带 CRD（kafka.strimzi.io/v1），必须先于 Kustomize 中的 Kafka / KafkaNodePool / KafkaTopic 安装
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version 1.3.1 \
  --kube-context "kind-$CLUSTER" --namespace kafka --create-namespace \
  -f "$ROOT/deploy/k8s/kafka/strimzi-values.yaml" --wait

echo "==> 7/7 部署应用 + Istio 策略 + APISIX + 可观测性 + Kafka（Kustomize）"
# 密钥：仓库中没有任何明文密钥。先生成 / 补齐 deploy/compose/.env（幂等），再据此创建各命名空间的 Secret
python3 "$ROOT/scripts/gen-secrets.py"
"$ROOT/scripts/k8s-secrets.sh" "kind-$CLUSTER"
kustomize build --load-restrictor LoadRestrictionsNone "$ROOT/deploy/k8s/overlays/kind" | "${K[@]}" apply -f -
"${K[@]}" -n simple wait --for=condition=complete job/migrate --timeout=300s
"${K[@]}" -n simple rollout status deploy --timeout=300s
"${K[@]}" -n gateway rollout status deploy/apisix --timeout=180s
"${K[@]}" -n observability rollout status deploy --timeout=300s
"${K[@]}" -n observability rollout status ds/otel-collector --timeout=180s
# Kafka 由 Operator 异步创建（拉取镜像 + 首次格式化 KRaft 存储），Ready 条件代表 broker 与 entity operator 均就绪
"${K[@]}" -n kafka wait kafka/simple-kafka --for=condition=Ready --timeout=600s
"${K[@]}" -n kafka wait kafkatopic/simple.order-events --for=condition=Ready --timeout=180s
"${K[@]}" -n simple rollout status deploy/analytics --timeout=300s
"${K[@]}" -n monitoring rollout status deploy/alert-sink --timeout=180s
echo
echo "完成：前端 http://localhost:18080/   GraphQL http://localhost:18080/graphql   Prometheus http://localhost:19090/"
echo "      Grafana http://localhost:13000/ （匿名只读；admin 密码：deploy/compose/.env 中的 GRAFANA_ADMIN_PASSWORD）"
