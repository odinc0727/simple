# Kubernetes 部署（kind + Istio + Gateway API + APISIX + Prometheus）

本目录把 compose 中的同一套镜像部署到本地 kind 集群，并在其上演示 **网关限流 / 网关熔断**（APISIX）与
**网格熔断 / 异常检测 / 重试 / 超时**（Gateway API HTTPRoute + Istio）。南北向入口与东西向路由都用 Kubernetes **Gateway API**（Istio 实现）；
项目没有使用过 ingress-nginx，也不使用 Ingress 资源。注意：APISIX 与入口网关**只存在于 K8S**，compose 栈里没有网关。以下所有命令与结果均在开发机（box，Linux 6.12，8 vCPU / 15 GiB）上
实际执行过（2026-11-26，Asia/Shanghai）；未验证的部分在文末单独列出。

## 1. 组成

| 目录 | 内容 | 官方文档 |
|---|---|---|
| `kind/cluster.yaml` | 1 控制面 + 3 worker；kube-proxy **nftables** 模式；端口映射 18080→入口网关(NodePort 30080)、19090→Prometheus(30090)、13000→Grafana(30300) | https://kind.sigs.k8s.io/docs/user/configuration/ |
| `istio/istio-operator.yaml` | istioctl 安装：minimal（仅 istiod）、JSON 访问日志、指标合并、原生 sidecar、**原生 nftables**、proxyStatsMatcher | https://istio.io/latest/docs/setup/install/istioctl/ |
| `prometheus/values.yaml` | prometheus-community/prometheus chart 值（按注解抓取 + 抓取 Istio 合并指标） | https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus |
| `base/` | 命名空间（`simple` 开启 sidecar 注入）、CloudNativePG `Cluster`（3 实例）、`RabbitmqCluster`（3 节点）、Redis Cluster（6 Pod StatefulSet）、postgres-exporter、每日备份 CronJob、迁移 Job、平台维护进程 maintenance；以目录方式引用 10 个服务自有的 `services/<name>/deploy`（Deployment / Service / HPA / PDB） | https://kubectl.docs.kubernetes.io/references/kustomize/ |
| `mesh/` | PeerAuthentication（STRICT mTLS）；引用各服务自有的 `services/<name>/deploy/mesh`：DestinationRule（连接池 + 异常检测，保留在 Istio 资源里）、`http-route.yaml`（GAMMA HTTPRoute：超时 + 重试，取代原 VirtualService） | https://gateway-api.sigs.k8s.io/docs/mesh/mesh-overview/ ，https://istio.io/latest/docs/reference/config/networking/ |
| `gateway/` | `ingress.yaml`：Gateway API 入口（Gateway `simple-ingress` + HTTPRoute `apisix`，Istio 自动部署 2 副本入口网关 + PDB，NodePort 30080）；APISIX 3.21 standalone（2 副本 + PDB，ClusterIP，仅接收网格 mTLS；YAML 配置，无 etcd）：limit-req / limit-count / limit-conn / api-breaker / prometheus / request-id / **opentelemetry**；压测专用路由 `graphql-loadtest`（key-auth 消费者 `loadtest`，按消费者计数） | https://apisix.apache.org/docs/apisix/deployment-modes/#standalone |
| `observability/` | 命名空间 `observability`（不注入 sidecar）：OTel Collector DaemonSet（OTLP + 采集 `/var/log/pods`）、Tempo、Loki、Grafana（预置数据源与“simple 总览”看板，复用 compose 配置） | https://opentelemetry.io/docs/collector/ |
| `kafka/` | 命名空间 `kafka`（不注入 sidecar）：Strimzi 管理的 Kafka 4.3.2（KRaft，单个 broker+controller 节点池，5Gi PVC）、Kafka Exporter（消费组 lag）、KafkaTopic `simple.order-events`（6 分区）；`strimzi-values.yaml` 为 Operator 的 Helm 值 | https://strimzi.io/docs/operators/latest/deploying |
| `components/kafka-analytics/` | Kustomize Component：引用 `services/analytics/deploy`（Kafka 消费者，进网格）+ 给 order 加 `KAFKA_BROKERS` 打开 Kafka relay | https://kubectl.docs.kubernetes.io/guides/config_management/components/ |
| `e2e/loadtest/` | 集群内 k6 Job（不注入 sidecar），经入口网关 → APISIX 压 GraphQL | https://grafana.com/docs/k6/latest/ |
| [`CONVENTIONS.md`](CONVENTIONS.md) | 服务清单与平台层的分工；HPA / PDB / DestinationRule / HTTPRoute 的通用取值理由 | |
| `overlays/kind/` | 汇总 base / mesh（含 Gateway API 路由）/ gateway（含入口 Gateway）/ observability / kafka + kafka-analytics 组件，并打开 OTel（`OTEL_SDK_DISABLED=false`） | |
| `demos/` | 故障演练清单：`pricing-faulty.yaml`（异常检测）、`pricing-slow.yaml`（超时）、`promotion-dead.yaml`（TCP consecutiveGatewayErrors）、`recommendation-tight-pool.yaml`（连接池溢出） | |

为什么是这些选择：
- **kube-proxy nftables + Istio nativeNftables**：开发机内核未编译 `xt_statistic` / `xt_owner`（`CONFIG_NETFILTER_XT_MATCH_OWNER is not set`），
  iptables 模式的 kube-proxy 与 istio-init 都会失败；nftables 模式不依赖这些 xtables 扩展。
  https://kubernetes.io/docs/reference/networking/virtual-ips/#proxy-mode-nftables ，https://istio.io/latest/news/releases/1.27.x/announcing-1.27/ （Native nftables Support in Sidecar Mode）
- **入口方案：Gateway API 由 Istio 实现，APISIX 继续 standalone**（而不是 APISIX Ingress Controller）。理由（均已核实，见 docs/VERSIONS.md「Gateway API」）：
  1. APISIX Ingress Controller 2.2.0 基于 Gateway API 1.6.0，要求 experimental 通道 CRD，并把限流 / 熔断 / 鉴权 / 追踪改写成它自己的 CRD
     （PluginConfig / Consumer…）；现有 `apisix.yaml` 是已经实测过的单一来源，改写要重新验证全部插件行为，收益只是换一个入口 API。
  2. Istio 1.32 已经在跑（网格），它的 Gateway API 实现支持 standard 通道、自动生成入口网关 Deployment/Service，并可用 ConfigMap 加 PDB / 多副本，
     同一个控制面同时服务入口与网格路由（GAMMA），不增加新的控制器。
  3. 入口网关只做接入、负载均衡、总超时与"未处理请求"重试；路由级限流 / 熔断 / key-auth / 追踪仍由 APISIX 决定，效果不变（第 3 节实测）。
  代价：多一跳（入口网关 → APISIX；没有做迁移前后同条件的对比压测，300/s 下端到端 p95 约 14ms，见第 12 节）。compose 没有 APISIX，原来就不存在"compose 与 K8S 共用路由"，此处如实写明。
- **mesh 路由用 HTTPRoute 而不是 GRPCRoute**：GRPCRoute v1 没有 timeouts / retry 字段，Istio 1.32 也不为它生成超时与重试（docs/VERSIONS.md）。
- **Istio 用 istioctl 而非 Helm**：核实时官方 Helm 仓库尚无 1.32.0 chart（见 `docs/VERSIONS.md`）。
- **APISIX 进网格**：`gateway` 命名空间也注入 sidecar；入口网关 → APISIX 走 mTLS，APISIX 的 PeerAuthentication 为 STRICT（实测集群内不带 sidecar 的明文请求被拒）；
  上游 `pass_host: node`，因此 APISIX → bff/web 走 mTLS 并受 DestinationRule / HTTPRoute 约束。
- **OTel**：base 中 `OTEL_SDK_DISABLED=true`（可单独部署 base 而无需 Collector）；overlays/kind 打开并指向
  `otel-collector.observability`（Go/Python/Node 走 OTLP/gRPC :4317，C/C++ 走 OTLP/HTTP :4318/v1/traces）。
- **Kafka（M8）用 Strimzi 部署**：Operator 由 Helm 安装（chart 自带 CRD，必须先于 Kustomize 中的 Kafka CR），Kafka 放在独立命名空间
  `kafka` 且不进网格（Strimzi 自身用 TLS 做内部通信；simple 中的客户端经 sidecar 出站，目标无 sidecar 时 Istio 自动用明文）。
  base 不依赖 Kafka：analytics 与 order 的 `KAFKA_BROKERS` 放在 Component `components/kafka-analytics`，只有 overlays/kind 引入。
  Strimzi 1.3.1 最高支持 Kafka 4.3.2（compose 为 4.4.0），见 docs/VERSIONS.md。

## 2. 启动 / 清理

```bash
# 密钥：仓库中没有明文密钥。k8s-up.sh 第 7 步先运行 scripts/gen-secrets.py（生成 / 补齐 deploy/compose/.env，幂等），
#   再运行 scripts/k8s-secrets.sh 创建 simple-secrets / rabbitmq-users / k6-loadtest / apisix-secrets / grafana-admin。
#   手工 kustomize apply 前也要先跑这两个脚本，否则 Pod 停在 CreateContainerConfigError（找不到 Secret）。详见 docs/secrets.md
# 先在 compose 中构建镜像（脚本只 kind load 本地 simple/* 镜像，公共镜像由节点直接拉取）
docker compose -f deploy/compose/compose.yaml build
scripts/k8s-up.sh                         # 约 6 分钟：kind → Gateway API CRD → istioctl → helm prometheus → … → kustomize apply → 等待就绪（实测 5 分 48 秒）
kubectl -n simple get pods                # 每个应用 2/2（应用 + istio-proxy 原生 sidecar），migrate Job Completed
kind delete cluster --name simple         # 清理
```

入口：前端 http://localhost:18080/ ，GraphQL http://localhost:18080/graphql ，Prometheus http://localhost:19090/ ，Grafana http://localhost:13000/ （匿名只读；admin 密码为 `deploy/compose/.env` 中的 `GRAFANA_ADMIN_PASSWORD`）

实测：
```bash
GRAPHQL_URL=http://localhost:18080/graphql e2e/smoke-graphql.sh   # → GRAPHQL SMOKE OK（下单→支付→paid、客户隔离、风控拒单、taskStatus）
WEB_URL=http://localhost:18080 npm --prefix services/web run e2e        # → E2E OK（无头 Chrome 走 APISIX）
```
Prometheus 活动目标全部 `up`：apisix、bff、inventory、notification、order、payment-adapter、postgres、pricing×2、promotion、
rabbitmq、recommendation、risk、analytics、Kafka broker / Kafka Exporter（:9404）、istiod、kubernetes-*。

2026-11-25（UTC-8）删除集群后从零执行 `scripts/k8s-up.sh`：4 分 37 秒完成（退出码 0），5 个 Secret 创建成功，
迁移 Job 输出 `role passwords set: 10`；随后 smoke-graphql、浏览器 e2e、verify-tracing（11 个服务）、集群内 k6 全部通过。
APISIX：不带 key 100 个并发请求 13 × 200 / 87 × 429；带 `.env` 中的 `LOADTEST_KEY` 100 × 200；旧的、曾提交在仓库里的
key → 401 `Invalid API key in request`。Grafana：生成的 admin 密码可登录；`admin/admin` 只会落到匿名 Viewer（建文件夹 403）。

## 3. 演示 1：APISIX 网关限流与熔断

`/graphql` 路由：`limit-req`（每 IP 20 rps，突发 10）+ `limit-count`（每 IP 600 次/分钟，返回 `X-RateLimit-*` 头）
+ `limit-conn`（并发 50）+ `api-breaker`（上游连续 3 次 5xx → 熔断，最长 30s）。

```bash
# 限流：100 个请求、并发 50
seq 1 100 | xargs -P 50 -I{} curl -s -o /dev/null -w '%{http_code}\n' localhost:18080/graphql \
  -H 'content-type: application/json' -d '{"query":"{ __typename }"}' | sort | uniq -c
#   实测（迁到 Gateway API 入口后重跑）：44 × 200，56 × 429
curl -si localhost:18080/graphql -H 'content-type: application/json' -d '{"query":"{ __typename }"}' | grep -i x-ratelimit
#   x-ratelimit-limit: 600 / x-ratelimit-remaining: 599 / x-ratelimit-reset: 60

# 网关熔断：让 bff 没有可用实例
kubectl -n simple scale deploy/bff --replicas=0
for i in $(seq 6); do curl -s localhost:18080/graphql -H 'content-type: application/json' -d '{"query":"{ __typename }"}'; echo; done
#   实测（Gateway API 入口，第 12 节）：前几次 "no healthy upstream"（503，来自 sidecar），随后由 api-breaker 直接返回
#   {"errors":[{"message":"upstream circuit open","extensions":{"code":"UNAVAILABLE"}}]}（503，不再打到上游）
kubectl -n simple scale deploy/bff --replicas=1     # 恢复后半开试探成功，之后 8/8 返回 200
```
Prometheus：`sum by (code)(apisix_http_status)` 可看到 200 / 429 / 503 计数。

## 4. 演示 2：Istio 异常检测（被动熔断）+ 重试

`demos/pricing-faulty.yaml` 部署一个带 `app=pricing` 标签、对所有 gRPC 调用返回 503 的 nginx，与两个正常 pricing 一起进入负载均衡。

```bash
kubectl apply -f e2e/drills/k8s/pricing-faulty.yaml
kubectl -n simple port-forward deploy/order 18081:8080 &
for i in $(seq 20); do curl -s -X POST localhost:18081/v1/orders -H "Idempotency-Key: od-$i-$RANDOM" \
  -d '{"customer_id":"019abb00-0000-7000-8000-000000000002","items":[{"product_id":"019abb00-0000-7000-8000-000000000105","quantity":1}],"ship_to":{"lon":120.1,"lat":30.2}}' >/dev/null; done
kubectl -n simple exec deploy/order -c istio-proxy -- pilot-agent request GET stats | grep -E 'pricing.*(ejections_enforced_total|ejections_active|upstream_rq_retry)'
kubectl -n simple exec deploy/order -c istio-proxy -- pilot-agent request GET clusters | grep 'pricing' | grep -E 'health_flags|rq_error'
kubectl delete -f e2e/drills/k8s/pricing-faulty.yaml
```
实测（20 单全部成功、无一降级）：
```
outlier_detection.ejections_enforced_total: 1     # 坏实例被逐出
outlier_detection.ejections_active: 1
upstream_rq_retry: 5 / upstream_rq_retry_success: 5   # 命中坏实例的 5 次请求都在其它实例上重试成功
10.244.0.24:8001::rq_error::5  health_flags::/failed_outlier_check   # 恰好 5 次（consecutive5xxErrors: 5）后逐出
```
注意：存储函数 `order_svc.place_order` 有每客户每分钟 30 单的业务配额（`p_max_per_minute`，见 `services/order/migrations/0005_order.sql`），演示时每分钟每客户不要超过 30 单，否则返回 `order_quota_exceeded`。

## 5. 演示 3：HTTPRoute 超时 + 应用降级

`demos/pricing-slow.yaml` 部署一个“卡住”的 pricing（nginx 代理到不可路由地址 192.0.2.1）。为了让它成为唯一端点，
并区分是网格超时还是应用 deadline，临时把真 pricing 缩到 0、把 order 的 `PRICING_TIMEOUT` 调到 2s：

```bash
kubectl apply -f e2e/drills/k8s/pricing-slow.yaml
kubectl -n simple scale deploy/pricing --replicas=0
kubectl -n simple set env deploy/order PRICING_TIMEOUT=2s
# 下单（同上）→ 实测 HTTP 201，"pricing_degraded": true，耗时 0.5–1.1s（order 应用内对 Quote 有一次重试）
kubectl -n simple logs deploy/order -c istio-proxy | grep PricingService
#   {"path":"/simple.pricing.v1.PricingService/Quote","response_flags":"UT","duration":301,...}   ← HTTPRoute timeouts.request: 300ms 生效
kubectl -n simple logs deploy/order -c order | grep degrade
#   "pricing unavailable, degrade to list price" err="rpc error: code = DeadlineExceeded ..."
# 恢复
kubectl delete -f e2e/drills/k8s/pricing-slow.yaml
kubectl -n simple scale deploy/pricing --replicas=2
kubectl -n simple set env deploy/order PRICING_TIMEOUT=300ms
```
统计：`upstream_rq_timeout` 递增。迁到 HTTPRoute 后 `upstream_rq_retry` **不再**因超时递增（见第 12 节：Gateway API 的重试不含 reset，单次尝试超时不重试）。

> 为什么不用 Istio 的故障注入（VirtualService `fault.delay`，Gateway API 没有对应字段）演示超时：Envoy 的 fault 过滤器位于 router 之前，注入的延迟**不计入**路由超时。
> 实测 delay=1s 时请求耗时 ~1s 且成功（`response_flags: DI`），因此改用真实的慢上游。
> https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/fault_filter

## 6. 演示 4：promotion（纯 TCP）consecutiveGatewayErrors 异常检测

`demos/promotion-dead.yaml`：一个带 `app=promotion` 标签、8002 端口无人监听的 Pod（健康检查走 nginx :8090），进入 promotion 负载均衡。

```bash
kubectl apply -f e2e/drills/k8s/promotion-dead.yaml
# bRPC 客户端（pricing → promotion）是单条长连接，TCP 负载均衡只在建连时发生，所以用短连接制造新连接：
kubectl -n simple exec deploy/pricing -c pricing -- sh -c 'for i in $(seq 1 30); do curl -s -o /dev/null -m1 http://promotion:8002/health; done'
kubectl -n simple exec deploy/pricing -c istio-proxy -- pilot-agent request GET clusters | grep 'promotion.*8002.*health_flags'
#   实测：坏端点 cx_connect_fail 5 次后 health_flags::/failed_outlier_check
kubectl -n simple exec deploy/pricing -c istio-proxy -- pilot-agent request GET stats | grep promotion.*ejections_enforced_consecutive_gateway_failure
#   实测：1
kubectl delete -f e2e/drills/k8s/promotion-dead.yaml
```
2026-11-25（UTC-8）原样重跑：健康端点 `cx_connect_fail::0 health_flags::healthy`，坏端点 `cx_connect_fail::5`、
`health_flags::/failed_outlier_check`，`ejections_enforced_consecutive_gateway_failure: 1`，与上面一致。
`pilot-agent request` 会在 stderr 打印一行 `GOMEMLIMIT is already set` 的 INFO 日志，可忽略。

> 局限：TCP 层异常检测只影响**新连接**；pricing 已建立的 bRPC 长连接不受影响。

## 7. 演示 5：连接池溢出（recommendation）

`demos/recommendation-tight-pool.yaml` 把 recommendation 的 DestinationRule 改为 `http2MaxRequests: 1`、`http1MaxPendingRequests: 1`、`maxConnections: 1`。

```bash
kubectl apply -f e2e/drills/k8s/recommendation-tight-pool.yaml
# 直接打 bff（port-forward 绕过 APISIX：网关按 IP 限流 20 rps/突发 10，60 并发会先被 429，看不到网格连接池效果）
kubectl -n simple port-forward deploy/bff 14000:4000 &
curl -s localhost:14000/metrics | grep 'bff_degraded_total{reason="recommendation_unavailable"'   # 记下起始值（首次降级前不存在该序列）
# 并发 60 个 GraphQL 商品列表（5 个商品，每个查 3 个相似推荐 → 共 300 次 bff→recommendation gRPC）
Q='{"query":"{ products { id similar(limit: 3) { id } } }"}'
seq 1 60 | xargs -P 60 -I{} curl -s -o /tmp/r{}.json -w '%{http_code}\n' localhost:14000/graphql \
  -H 'content-type: application/json' -d "$Q" | sort | uniq -c
cat /tmp/r*.json | grep -o '"similar":\[\]' | wc -l                     # 空的相似列表数（= 被降级的次数）
curl -s localhost:14000/metrics | grep 'bff_degraded_total{reason="recommendation_unavailable"'
kubectl -n simple exec deploy/bff -c istio-proxy -- pilot-agent request GET stats | grep 'recommendation.*overflow'
kubectl -n simple logs deploy/bff -c istio-proxy --since=2m | grep -c '"response_flags":"UO"'
kustomize build deploy/k8s/mesh | kubectl apply -f -      # 恢复
kill %1; rm -f /tmp/r*.json
```
实测（2026-11-25，UTC-8，重跑上述命令原文）：60/60 HTTP 200；300 个相似列表中 211 个为空（BFF 降级，页面仍可用）；
`bff_degraded_total{reason="recommendation_unavailable"}` 从无到 211；bff sidecar 2 分钟内访问日志 658 条 `response_flags=UO`；
`upstream_rq_active_overflow` 655、`upstream_rq_pending_overflow` 4（Envoy 计数器自 sidecar 启动累计）。
被触发的主要是 **active 溢出**（`http2MaxRequests: 1`），不是 pending 溢出；proxyStatsMatcher 需包含 `.*overflow.*` 才能看到这些统计。
紧接着按本节代码块原文再跑一次：60/60 HTTP 200，空列表 197，计数器 211→408（增量 197，与空列表数一致），
`upstream_rq_active_overflow` 累计到 1356。上一版文档只有注释没有实际命令，本次补齐；空列表数取决于并发时序，每次不同。

## 8. 链路追踪 / 日志（集群内）

```bash
GRAPHQL_URL=http://localhost:18080/graphql \
TEMPO_URL=http://localhost:13000/api/datasources/proxy/uid/tempo \
LOKI_URL=http://localhost:13000/api/datasources/proxy/uid/loki \
EXPECT=apisix,bff,order,inventory,notification,pricing,promotion,risk,recommendation,payment-adapter,analytics \
e2e/verify-tracing.sh
#   实测：TRACING OK，11 个服务（含 apisix `POST /graphql`、C++ 与 C 服务、经 Kafka 的 analytics `process order.created`）在同一 trace；
#   链路 apisix → bff → order → publish order.created → inventory/notification process order.created
```

APISIX 3.21 的坑（均已实测）：`opentelemetry` 不在默认插件列表，`config.yaml` 需显式列出 `plugins:`；
Collector 地址必须写在 `apisix.yaml` 的 `plugin_metadata`（写在 `plugin_attr` 报 "plugin_metadata is required"）；
`apisix.yaml` 中**注释里的** `${{VAR}}` 也会被环境变量替换，变量不存在时 APISIX 启动失败。

## 9. Kafka 旁路与 analytics（Strimzi）

```bash
kubectl -n kafka get kafka,kafkanodepool,kafkatopic,pods,pvc
#   实测：simple-kafka READY True；dual-role-0 / entity-operator / kafka-exporter / strimzi-cluster-operator 均 Running；
#         KafkaTopic simple.order-events 6 分区 READY True；PVC data-0-simple-kafka-dual-role-0 5Gi Bound（standard）
P="kubectl -n simple exec "$(kubectl -n simple get cluster postgres -o jsonpath={.status.currentPrimary})" -c postgres -- psql -U postgres -d simple -At -c"
$P "select (select count(*) from order_svc.outbox), (select count(*) from order_svc.outbox where kafka_published_at is null), (select count(*) from analytics_svc.inbox)"
#   实测：首次打开 relay 时存量 1211 条 outbox 在 30 秒内全部写入 Kafka（1211|0|1211）；
#         再跑 smoke-graphql + verify-tracing 后 1215|0|1215（outbox 总数 = 已写 Kafka = analytics 去重入库）
$P "select count(*) from (select o.aggregate_id from analytics_svc.inbox i join order_svc.outbox o on o.id=i.event_id group by 1 having count(distinct i.kafka_partition)>1) x"
#   实测：0（同一订单的事件只落一个分区）
kubectl -n kafka exec simple-kafka-dual-role-0 -- /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group analytics
#   实测：6 个分区 LAG 全为 0，LOG-END-OFFSET 之和 1215
```

Prometheus（实测有数据）：`sum(kafka_consumergroup_lag{consumergroup="analytics"})`（Kafka Exporter，=0）、
`sum(analytics_events_total)`（=1213，与当时 inbox 一致）、`kafka_server_brokertopicmetrics_*`（Strimzi Metrics Reporter :9404）。
Kafka broker 与 Kafka Exporter 通过 Pod 注解被 `kubernetes-pods` 任务抓取，analytics 经 Istio 合并指标抓取。

注意：order 先于 Kafka 就绪时，relay 第一次发送会报 `produce 500 records: context deadline exceeded`，
随后自动重试成功（outbox 第二个游标 `kafka_published_at` 保证不丢，见 docs/kafka.md）。

## 10. 压测（集群内 k6）与线程转储

见 [docs/runbooks/load-testing.md](../../docs/runbooks/load-testing.md)（实测 200 rps × 60s，12001 请求 0 失败，p95 13.71ms）
与 [docs/runbooks/thread-dumps.md](../../docs/runbooks/thread-dumps.md)（`kubectl debug` 临时容器 + gdb / py-spy）。

## 11. 观测数据持久化（PVC）

Tempo（`tempo-data` 2Gi，/var/tempo：WAL + 块）、Loki（`loki-data` 2Gi，/loki）、Grafana（`grafana-data` 512Mi，/var/lib/grafana）
与 Prometheus（chart `server.persistentVolume`，4Gi）都使用 kind 默认 StorageClass `standard`（local-path）动态供给的 PVC；
RWO 卷配合 `strategy: Recreate`。

```bash
kubectl get pvc -n observability; kubectl get pvc -n monitoring        # 实测：4 个 PVC 均 Bound（standard）
# 先写入数据：跑一次 verify-tracing 拿到 trace_id，在 Grafana 建一个文件夹，记下当前时间 T0 的指标值
kubectl -n observability delete pod -l 'app in (tempo,loki,grafana)'
kubectl -n monitoring delete pod -l app.kubernetes.io/name=prometheus
# 重建后再查：Tempo /api/v2/traces/<trace_id>、Loki {service_name=~".+"} |= "<trace_id>"、Grafana /api/folders、
#   Prometheus query?time=T0
```
实测（2026-11-25，UTC-8）：重建前 trace `b2e4ee65…` 写入，删除 4 个 Pod 后：Prometheus 在 T0 的 `sum(analytics_events_total)`
仍为 1217；Tempo 仍返回该 trace 的 67 个 span；Loki 仍查到 5 行带该 trace_id 的日志；Grafana 手工创建的文件夹仍在。

## 12. Gateway API 迁移（入口 + 网格）：验证记录

2026-11-27（Asia/Shanghai）在 box 上用 `scripts/k8s-up.sh` 从零重建 kind 后实测（用时 5 分 48 秒，退出码 0）。版本与来源见 docs/VERSIONS.md「Gateway API」。

**资源状态**：Gateway `simple-ingress` `Accepted / Programmed / ResolvedRefs = True`，监听器 `attachedRoutes=1`；9 个 HTTPRoute（`apisix` + 8 个网格路由）
全部 `Accepted / ResolvedRefs = True`；集群里没有 VirtualService、没有 Ingress；`istioctl analyze -A` 没有与 Gateway API 相关的告警。
入口网关 `simple-ingress-istio` 与 APISIX 各 2 副本（分在不同 worker）、各有 PDB（minAvailable 1）。

**映射（原 VirtualService → HTTPRoute，`istioctl proxy-config routes` 核对）**：

| 服务（端口） | 超时 request / backendRequest | 重试 | Envoy 实际生成（retryOn 均为 connect-failure,refused-stream,unavailable,cancelled） |
|---|---|---|---|
| pricing 8001 | 300ms / 300ms | 2 | timeout 0.3s，n=2，perTry 0.3s |
| risk 8003 | 150ms / 100ms | 1 | timeout 0.15s，n=1，perTry 0.1s |
| recommendation 8004 | 200ms / 200ms | 2 | timeout 0.2s，n=2，perTry 0.2s |
| inventory 8080 / 9090 | 2s / 1s | 2 | timeout 2s，n=2，perTry 1s |
| order 8080 / 9090 | 3s / 1500ms | 2 | timeout 3s，n=2，perTry 1.5s |
| bff 4000 | 10s / 10s | 1 | timeout 10s，n=1，perTry 10s |

- **能平移**：路由总超时、重试次数、单次尝试超时（`backendRequest`）、按"后端未处理"的条件重试。
- **不能平移（已写在 [CONVENTIONS.md「HTTPRoute」](CONVENTIONS.md#httproute)）**：原 pricing / recommendation 的 `retryOn: reset`。Envoy 把"单次尝试超时"算作 reset，
  所以原配置是"150ms 没回就换实例再试一次"。Gateway API 的 retry 条件里没有 reset：第一版照搬 `backendRequest: 150ms`，实测慢 pricing 时
  访问日志 `UT`、耗时 ≈150ms、`upstream_rq_retry` 不增长——总预算被砍半。因此这两条路由把 `backendRequest` 设成与 `request` 相同
  （重测：`UT`、301ms），放弃"超时换实例重试"（只读调用，应用侧有重试与降级）。
- **没有要平移的内容**：权重分流（原 VirtualService 没有）。**仍在 Istio 资源里**：DestinationRule（连接池 / 异常检测 / 负载均衡）、PeerAuthentication STRICT。
- **bRPC**：pricing / risk 的同端口 gRPC + HTTP 由 Service 端口 `appProtocol: grpc` 决定（Envoy 按 HTTP/2 处理），HTTPRoute 生效（上表 8001 / 8003 的路由）；
  promotion 是 baidu_std 私有协议，端口 `tcp`，`istioctl proxy-config listeners` 显示 `tcp_proxy` → 仍是 TCP 代理，没有路由，异常检测演练正常。

**入口行为**（宿主机 `127.0.0.1:18080`，经 Gateway API 入口网关 → APISIX）：
- 前端 200；GraphQL 200；`GRAPHQL SMOKE OK`；浏览器 e2e `E2E OK`；`e2e/verify-tracing.sh` → `TRACING OK`（apisix、bff、order、inventory、notification、pricing、promotion、risk、recommendation、payment-adapter、analytics 共 11 个服务在同一 trace）。
- 限流：100 请求 / 并发 50 → 44 × 200，56 × 429；`x-ratelimit-limit: 600` 头正常。key-auth：正确 key 100 × 200，错误 key 401。
- APISIX 熔断（bff 缩到 0）：先 5 次 sidecar 的 `no healthy upstream`（503），随后 api-breaker 直接返回 `upstream circuit open`；恢复后 8/8 返回 200。
- **迁移中发现并修复**：APISIX 在 sidecar 后面，所有请求的 `remote_addr` 都是 127.0.0.6，按 IP 的限流退化成全局限流。`config.yaml` 加了 `real_ip_header: X-Forwarded-For` +
  `real_ip_recursive` + 只信任本机 sidecar；之后集群内不同 Pod 的请求在 APISIX 访问日志里是各自的 IP，客户端伪造的 `X-Forwarded-For: 1.2.3.4` 不会被采用。
  经 kind NodePort 进来的宿主机流量被 kube-proxy SNAT，仍是同一个节点地址（kind 限制）。
- APISIX Service 现在是 ClusterIP + PeerAuthentication STRICT：集群内无 sidecar 的 Pod 访问 `apisix.gateway:9080` / `order.simple:8080` / `bff.simple:4000` 都被拒（curl 退出码 56），
  访问入口网关 `simple-ingress-istio.gateway:80` 200。k6 因此改为打入口网关 Service。

**网格演练（在 HTTPRoute 下重跑第 4–7 节）**：
- 异常检测 + 重试：20 单全部 201、0 降级；`ejections_enforced_total: 1`，坏实例 `rq_error::5` 后 `/failed_outlier_check`；`upstream_rq_retry: 5 / retry_success: 5`。
- 超时：慢 pricing 唯一端点，HTTP 201 + `pricing_degraded: true`；order sidecar 访问日志 `response_flags: UT`、`duration` 301ms，`upstream_rq_timeout` 递增。
- promotion（TCP）：坏端点 `cx_connect_fail::5`、`/failed_outlier_check`，`ejections_enforced_consecutive_gateway_failure: 1`。
- 连接池溢出：60/60 HTTP 200，300 个相似列表中 180 个降级为空，`upstream_rq_active_overflow` 663。

**补测（此前只改了配置）**：`INVENTORY_TIMEOUT=2s` 在 order Deployment 里生效；CNPG 的 `shared_preload_libraries = pg_stat_statements,auto_explain`、`auto_explain.log_min_duration=200`、
`sample_rate=0.1`、`pg_stat_statements` 已记录 3 万余次调用；把 `sample_rate` 临时调到 1 跑 250ms 的查询，Pod 日志里出现完整执行计划。
`e2e/seed/seed-load.sh --target k8s`：medium 数据集 COPY 71s（2 万商品 / 20.5 万客户 / 60 万订单）、校验、`VACUUM ANALYZE` 10s，`hot.json`（1 万客户样本）695 KB，`k6-hot` ConfigMap 创建成功；
`e2e/reconcile.sh --target k8s` 是新加的 K8S 对账。副本 `postgres-2/3` 复制延迟 < 1ms，订单数一致。

**压测与杀 Pod**（集群内 k6 Job，经入口网关 → APISIX，免限流消费者，300/s）：

| 场景 | 请求数 | 失败 | p95 | max | dropped | 对账 |
|---|---|---|---|---|---|---|
| 稳态 120s ×3 | 44092 / 43969 / 44178 | 0 / 0 / 0 | 14.34 / 15.08 / 14.32 ms | 319 / 229 / 215 ms | 0 | 3582 / 3637 / 3529 单，全部一致，Kafka lag 0 |
| 杀入口网关 Pod（优雅删除，第 30s） | 33101 | 0 | 14.07 ms | 174 ms | 0 | OK |
| 杀入口网关 Pod（`--grace-period=0 --force`） | 33016 | 0 | 13.61 ms | 315 ms | 22 | OK |
| 杀 APISIX Pod（优雅删除） | 33015 | 0 | 13.80 ms | 227 ms | 0 | OK |
| 杀 APISIX Pod（强制） | 33037 | 0 | 13.23 ms | 336 ms | 20 | OK |

kind 在 300/s 下没有资源问题（k6 `vus_max` 50）。杀 Pod 期间没有请求失败，入口网关到 APISIX 的 `upstream_rq_retry` 为 0：杀 Pod 的演练里没有触发需要重试的连接失败，所以这几次**没有**证明重试生效。
后补的专项演练见本节末尾“入口网关重试实证”。
替换 Pod 3–4 秒内 Ready。强制删除时的 20 余个 dropped_iterations 是 k6 在该瞬间的发压延迟，不是失败。

**入口网关重试实证**（`e2e/drills/ingress-retry-drill.sh`，2026-11-27）：在一个 APISIX Pod 的网络命名空间里加 nftables 规则，对 15006（sidecar 入站端口）的新建 TCP 连接回 RST，
入口网关看到的是 connect-failure，由 HTTPRoute 的 retry 换到另一个副本（Pod 仍 Ready，不会被摘除）。200 请求/s × 60s（只读 `{ __typename }`）：

| 组 | 请求 | 失败 | `upstream_rq_retry` | `retry_success` | `retry_limit_exceeded` |
|---|---|---|---|---|---|
| 对照（`NO_FAULT=1`） | 12001 | 0 | +0 | +0 | +0 |
| 注入故障 第 1 次 | 12001 | 10 | +6730 | +6410 | — |
| 注入故障 第 2 次 | 12000 | 17（0.14%） | +6650 | +6331 | +17 |

注入期间被拒绝的新连接 6667 个；重试次数约占请求数的 55%，其中 95% 以上重试成功，请求最终失败 0.08–0.14%，失败数与 `retry_limit_exceeded`（重试次数耗尽）吻合；
耗尽的具体原因没有进一步分析（`previous_hosts` 谓词只是尽量避开已试过的主机，选不到时会退回原主机）。
Envoy 配置里实际的 `retry_on` 为 `connect-failure,refused-stream,unavailable,cancelled`，`num_retries: 2`，主机谓词 `previous_hosts`（config_dump 实测）。

**告警实弹**：APISIX 缩到 0：`ApisixDown`、`KubeDeploymentScaledToZero` 触发；约 90 秒后新的 `IngressGateway5xxRate` firing 并到达 alert-sink（入口网关对 APISIX 的 `503 UH`）；恢复副本后入口 200。

## 13. 未验证 / 限制

- 观测组件已改用 PVC（见第 11 节“观测数据持久化”），但仍是单副本 + 节点本地盘（local-path）；生产应让 Tempo / Loki 使用对象存储、Prometheus 用远端存储或 Thanos / Mimir。
- Secret 由 `scripts/k8s-secrets.sh` 从开发机上的 `.env` 创建。etcd 静态加密已在 kind 上开启（secretbox，密钥在 gitignore 的 `deploy/k8s/kind/.encryption/`，k8s-up.sh 生成；实测 etcd 中 34 个 Secret 全部带 `k8s:enc:secretbox:v1:` 前缀）；密钥与集群同在开发机上，生产做法（KMS provider / External Secrets Operator / Vault）见 docs/secrets.md。
- Gateway API：入口有 HTTP（18080）和 HTTPS（18443，cert-manager 本地 CA 签发，`curl --cacert` 实测 200 / HTTP/2 / TLS 1.3；不带 CA 时 curl 报 60）两个监听器，没有做 HTTP→HTTPS 跳转（kind 只绑定 127.0.0.1，演示脚本仍走 HTTP）。证书是本地 CA，不被任何浏览器默认信任。
- 没有做"迁移前 / 后同条件"的 p95 对比；没有验证 Gateway API 的权重分流（原来就没有这类路由）。
- HPA 已为 10 个无状态服务、APISIX、入口网关配置（CPU 80%，ContainerResource）；analytics（Kafka 消费者，扩容受分区数限制）和 postgres-exporter 没有 HPA；消费者类服务按 CPU 扩容并不对应队列积压，需要 KEDA 之类按 lag 扩容，未做。kind 8 核 box 上纯下单约 100 单/s 无失败、150 单/s 开始因库存预留超时失败（见 docs/runbooks/load-testing.md），HPA 扩到 3 副本也没能改变这一点。
- 备份 PVC `postgres-backups` 已按实测 dump（medium 数据集 628 MiB）扩到 8Gi，并有 `BUDGET_MB` 预算裁剪（见 docs/runbooks/backup-restore.md）；kind 的 local-path 不强制 PVC 容量，真正的上限由预算脚本保证，生产存储类需自行验证配额。
