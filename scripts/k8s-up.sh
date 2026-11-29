#!/usr/bin/env bash
# =============================================================================
# 在 kind 中部署整套系统：kind（1 控制面 + 3 worker，etcd 中的 Secret 静态加密）+ Gateway API CRD + Istio(istioctl)
#   + metrics-server（HPA）+ Prometheus(Helm) + Strimzi(Helm) + cert-manager（入口 HTTPS 证书 / Operator webhook）
#   + CloudNativePG / RabbitMQ Cluster Operator（官方发布清单）+ 应用/策略/APISIX/Kafka/Redis/HPA(Kustomize)
#   用法：scripts/k8s-up.sh            （需要 docker、kind、kubectl、istioctl、helm、kustomize 在 PATH 中）
#   清理：kind delete cluster --name simple
# 镜像来自本地构建（第 1 步：基础镜像 + docker compose build + 迁移镜像），再 kind load 进节点。
#   C++ 服务依赖基础镜像：platform/cpp/images/brpc-base → platform/cpp/images/brpc-otel-base（见 README「快速开始」）
# 版本：kind v0.33.0 / kindest/node:v1.37.0 / Istio 1.32.0 / Helm 4.3.2 / Kustomize 5.8.3 /
#       prometheus-community/prometheus chart 30.0.1（Prometheus v3.16.0 / Alertmanager v0.35.1 / kube-state-metrics v2.20.0）/ APISIX 3.21.0 /
#       Strimzi 1.3.1（Kafka 4.3.2，KRaft）/ CloudNativePG 1.30.2 / RabbitMQ Cluster Operator 2.23.3
#       / cert-manager 1.21.3（Operator 2.20+ 依赖，用来签发 webhook 证书）/ Redis 8.12.0
#       / Gateway API v1.7.0（standard 通道；入口与网格路由都用它，实现方 Istio）/ metrics-server v0.9.1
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
  simple/analytics:dev simple/bff:dev simple/web:dev simple/maintenance:dev
)

echo "==> 1/9 构建镜像（基础镜像 → 各服务镜像 → 迁移镜像；均有缓存，重复执行很快）"
"$ROOT/platform/db/build-images.sh"
"$ROOT/platform/cpp/build-images.sh"
python3 "$ROOT/scripts/gen-secrets.py"      # compose 文件引用 .env 中的变量（幂等，已存在则不改）
docker compose -f "$ROOT/deploy/compose/compose.yaml" build --quiet
"$ROOT/platform/db/migrate/build.sh" simple/migrate:dev

echo "==> 2/9 创建 kind 集群（kube-apiserver 开启 Secret 静态加密）"
# 加密配置只在本机生成一次（密钥不入库，.gitignore 已排除 deploy/k8s/kind/.encryption/），集群重建时复用同一把密钥。
#   EncryptionConfiguration：https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/#understanding-the-encryption-at-rest-configuration
#   secretbox 需要 32 字节随机密钥（base64）：https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/#generate-the-encryption-key
ENC_DIR="$ROOT/deploy/k8s/kind/.encryption"
if [[ ! -f "$ENC_DIR/config.yaml" ]]; then
  mkdir -p "$ENC_DIR"
  (umask 077; cat > "$ENC_DIR/config.yaml" <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      # 第一个 provider 用于写入；identity 放在最后，只用于读取开启加密之前写入的明文数据
      - secretbox:
          keys:
            - name: key1
              secret: $(head -c 32 /dev/urandom | base64)
      - identity: {}
EOF
  )
fi
if ! kind get clusters | grep -qx "$CLUSTER"; then
  # cluster.yaml 里的 __ENCRYPTION_DIR__ 换成本机绝对路径（kind 的 extraMounts.hostPath 需要确定的宿主机路径）
  sed "s#__ENCRYPTION_DIR__#$ENC_DIR#" "$ROOT/deploy/k8s/kind/cluster.yaml" | kind create cluster --config - --wait 120s
fi

echo "==> 3/9 导入镜像（kind load docker-image）"
for img in "${images[@]}"; do
  kind load docker-image --name "$CLUSTER" "$img" >/dev/null
  echo "    loaded $img"
done

echo "==> 4/9 安装 Gateway API CRD（v1.7.0，standard 通道）"
# 入口（deploy/k8s/gateway/ingress.yaml：Gateway + HTTPRoute）与网格路由（services/<name>/deploy/mesh/http-route.yaml：GAMMA HTTPRoute）
#   都用 Gateway API，实现方是 Istio（istiod 默认开启 PILOT_ENABLE_GATEWAY_API，并自动创建 GatewayClass istio）。
#   standard 通道即可：本项目用到的 HTTPRoute timeouts / retry 在 v1.7.0 都已进入 standard（retry 于 v1.7.0 毕业，GEP-1731）。
#   --server-side：v1.6 起 CRD 超过 client-side apply 的 last-applied 注解大小上限。
#   先于 Istio 安装：Istio 官方步骤也是先装 CRD；istiod 启动后也会动态发现后装的 CRD。
#   Istio 1.32.0 文档示例与其 go.mod 用的是 v1.6.1；v1.7.0 对 v1 资源向后兼容，Istio 只设最低版本（无上限），
#   本仓库在 kind 上实测 v1.7.0 + Istio 1.32.0（见 docs/VERSIONS.md）。
#   https://gateway-api.sigs.k8s.io/guides/getting-started/#install-standard-channel
#   https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0
#   https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/#setup
"${K[@]}" apply --server-side --force-conflicts \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml >/dev/null
"${K[@]}" wait --for=condition=Established --timeout=60s \
  crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io

echo "==> 5/9 安装 Istio（istioctl）"
istioctl install --context "kind-$CLUSTER" -f "$ROOT/deploy/k8s/istio/istio-operator.yaml" -y

echo "==> 5b/9 安装 metrics-server v0.9.1（HPA 的 CPU 指标来源，Metrics API）"
#   官方发布清单：https://github.com/kubernetes-sigs/metrics-server/releases/tag/v0.9.1
#   kind 的 kubelet 用自签证书提供 10250 端口，metrics-server 默认校验会失败，官方 README 给的本地集群做法是加
#   --kubelet-insecure-tls（只影响 metrics-server → kubelet 这一跳）：https://github.com/kubernetes-sigs/metrics-server#configuration
"${K[@]}" apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1/components.yaml >/dev/null
"${K[@]}" -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls \
  || "${K[@]}" -n kube-system patch deploy metrics-server --type=json \
       -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' >/dev/null
"${K[@]}" -n kube-system rollout status deploy/metrics-server --timeout=180s

echo "==> 6/9 安装 Prometheus + Alertmanager + kube-state-metrics（Helm）"
# 先建 monitoring 命名空间中的告警规则 ConfigMap 与 alert-sink：chart 的 Prometheus Pod 挂载该 ConfigMap，缺失会卡在 ContainerCreating
kustomize build --load-restrictor LoadRestrictionsNone "$ROOT/deploy/k8s/monitoring" | "${K[@]}" apply -f -
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install prometheus prometheus-community/prometheus --kube-context "kind-$CLUSTER" \
  --namespace monitoring --create-namespace --version 30.0.1 -f "$ROOT/deploy/k8s/prometheus/values.yaml" --wait

echo "==> 7/9 安装 Strimzi Cluster Operator（Helm OCI chart，命名空间 kafka，只监视本命名空间）"
#   https://strimzi.io/docs/operators/latest/deploying#deploying-cluster-operator-helm-chart-str
#   chart 自带 CRD（kafka.strimzi.io/v1），必须先于 Kustomize 中的 Kafka / KafkaNodePool / KafkaTopic 安装
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version 1.3.1 \
  --kube-context "kind-$CLUSTER" --namespace kafka --create-namespace \
  -f "$ROOT/deploy/k8s/kafka/strimzi-values.yaml" --wait

echo "==> 8/9 安装 cert-manager、CloudNativePG 与 RabbitMQ Cluster Operator（官方发布清单，自带 CRD）"
#   CNPG：https://cloudnative-pg.io/docs/1.30/installation_upgrade/ （--server-side：CRD 超过 client-side apply 的注解大小限制）
#   RabbitMQ Cluster Operator 2.20+ 依赖 cert-manager 签发 webhook 证书，否则 Pod 会卡在
#     MountVolume secret "cluster-operator-webhook-server-cert" not found。
#     官方安装说明：https://www.rabbitmq.com/kubernetes/operator/install-operator
#     cert-manager 清单：https://cert-manager.io/docs/installation/kubectl/
"${K[@]}" apply --server-side --force-conflicts \
  -f https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.2/cnpg-1.30.2.yaml >/dev/null
"${K[@]}" apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml
"${K[@]}" -n cert-manager rollout status deploy --timeout=300s
"${K[@]}" -n cert-manager wait --for=condition=Ready pod --all --timeout=300s
# webhook 就绪后再装 Operator，否则 Certificate / Issuer 会报 connection refused / x509
for i in $(seq 1 30); do
  if "${K[@]}" apply -f https://github.com/rabbitmq/cluster-operator/releases/download/v2.23.3/cluster-operator.yml; then
    break
  fi
  if [[ "$i" -eq 30 ]]; then
    echo "RabbitMQ Cluster Operator 清单连续 30 次 apply 失败（多半是 cert-manager webhook 未就绪）" >&2
    exit 1
  fi
  sleep 3
done
"${K[@]}" -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s
"${K[@]}" -n rabbitmq-system rollout status deploy/rabbitmq-cluster-operator --timeout=300s

echo "==> 9/9 部署应用 + 网格策略（Gateway API HTTPRoute + Istio DestinationRule/PeerAuthentication）+ 入口（Gateway API + APISIX）+ 可观测性 + Kafka + 数据层集群（Kustomize）"
# 密钥：仓库中没有任何明文密钥。先生成 / 补齐 deploy/compose/.env（幂等），再据此创建各命名空间的 Secret
python3 "$ROOT/scripts/gen-secrets.py"
"$ROOT/scripts/k8s-secrets.sh" "kind-$CLUSTER"
kustomize build --load-restrictor LoadRestrictionsNone "$ROOT/deploy/k8s/overlays/kind" | "${K[@]}" apply -f -
# 数据层：CNPG 依次初始化主库并克隆 2 个副本；RabbitMQ 3 节点组成集群；Redis 6 个 Pod 就绪后组建集群
"${K[@]}" -n simple wait cluster.postgresql.cnpg.io/postgres --for=condition=Ready --timeout=600s
"${K[@]}" -n simple wait rabbitmqcluster/rabbitmq --for=condition=AllReplicasReady --timeout=600s
"$ROOT/scripts/k8s-redis-cluster.sh"
"${K[@]}" -n simple wait --for=condition=complete job/migrate --timeout=600s
"${K[@]}" -n simple rollout status deploy --timeout=300s
"${K[@]}" -n gateway rollout status deploy/apisix --timeout=180s
# 入口证书：cert-manager 先签本地 CA，再签入口证书（deploy/k8s/gateway/tls.yaml）
"${K[@]}" -n gateway wait certificate/simple-local-ca certificate/simple-ingress-tls --for=condition=Ready --timeout=180s
# 入口网关：Gateway Programmed 表示 Istio 已生成并配置好 Deployment/Service simple-ingress-istio
"${K[@]}" -n gateway wait gateway.gateway.networking.k8s.io/simple-ingress --for=condition=Programmed --timeout=180s
"${K[@]}" -n gateway rollout status deploy/simple-ingress-istio --timeout=180s
"${K[@]}" -n observability rollout status deploy --timeout=300s
"${K[@]}" -n observability rollout status ds/otel-collector --timeout=180s
# Kafka 由 Operator 异步创建（拉取镜像 + 首次格式化 KRaft 存储），Ready 条件代表 broker 与 entity operator 均就绪
"${K[@]}" -n kafka wait kafka/simple-kafka --for=condition=Ready --timeout=600s
"${K[@]}" -n kafka wait kafkatopic/simple.order-events --for=condition=Ready --timeout=180s
"${K[@]}" -n simple rollout status deploy/analytics --timeout=300s
"${K[@]}" -n monitoring rollout status deploy/alert-sink --timeout=180s
echo
echo "完成：前端 http://localhost:18080/   GraphQL http://localhost:18080/graphql   Prometheus http://localhost:19090/"
echo "      HTTPS https://localhost:18443/ （信任本地 CA：kubectl -n gateway get secret simple-local-ca -o jsonpath='{.data.ca\\.crt}' | base64 -d > /tmp/simple-ca.crt）"
echo "      Grafana http://localhost:13000/ （匿名只读；admin 密码：deploy/compose/.env 中的 GRAFANA_ADMIN_PASSWORD）"
