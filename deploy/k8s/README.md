# Kubernetes 部署（kind + Istio + APISIX + Prometheus）

本目录把 compose 中的同一套镜像部署到本地 kind 集群，并在其上演示 **网关限流 / 网关熔断**（APISIX）与
**网格熔断 / 异常检测 / 重试 / 超时**（Istio）。以下所有命令与结果均在开发机（box，Linux 6.12，8 vCPU / 15 GiB）上
实际执行过（2026-11-26，Asia/Shanghai）；未验证的部分在文末单独列出。

## 1. 组成

| 目录 | 内容 | 官方文档 |
|---|---|---|
| `kind/cluster.yaml` | 单节点集群；kube-proxy **nftables** 模式；端口映射 18080→APISIX(30080)、19090→Prometheus(30090) | https://kind.sigs.k8s.io/docs/user/configuration/ |
| `istio/istio-operator.yaml` | istioctl 安装：minimal（仅 istiod）、JSON 访问日志、指标合并、原生 sidecar、**原生 nftables**、proxyStatsMatcher | https://istio.io/latest/docs/setup/install/istioctl/ |
| `prometheus/values.yaml` | prometheus-community/prometheus chart 值（按注解抓取 + 抓取 Istio 合并指标） | https://github.com/prometheus-community/helm-charts/tree/main/charts/prometheus |
| `base/` | 命名空间（`simple` 开启 sidecar 注入）、PostgreSQL/RabbitMQ 单实例 StatefulSet、迁移 Job、10 个应用 | https://kubectl.docs.kubernetes.io/references/kustomize/ |
| `mesh/` | PeerAuthentication（STRICT mTLS）、DestinationRule（连接池 + 异常检测）、VirtualService（超时 + 重试） | https://istio.io/latest/docs/reference/config/networking/ |
| `gateway/` | APISIX 3.21 standalone（YAML 配置，无 etcd）：limit-req / limit-count / limit-conn / api-breaker / prometheus / request-id | https://apisix.apache.org/docs/apisix/deployment-modes/#standalone |
| `overlays/kind/` | 汇总以上三者 | |
| `demos/` | 故障演练清单：`pricing-faulty.yaml`（异常检测）、`pricing-slow.yaml`（超时） | |

为什么是这些选择：
- **kube-proxy nftables + Istio nativeNftables**：开发机内核未编译 `xt_statistic` / `xt_owner`（`CONFIG_NETFILTER_XT_MATCH_OWNER is not set`），
  iptables 模式的 kube-proxy 与 istio-init 都会失败；nftables 模式不依赖这些 xtables 扩展。
  https://kubernetes.io/docs/reference/networking/virtual-ips/#proxy-mode-nftables ，https://istio.io/latest/blog/2025/istio-nftables/
- **Istio 用 istioctl 而非 Helm**：核实时官方 Helm 仓库尚无 1.32.0 chart（见 `docs/VERSIONS.md`）。
- **APISIX 进网格**：`gateway` 命名空间也注入 sidecar（PERMISSIVE 接收外部流量），上游 `pass_host: node`，
  因此 APISIX → bff/web 走 mTLS 并受 DestinationRule/VirtualService 约束。
- **k8s 中关闭 OTel**（`OTEL_SDK_DISABLED=true`）：集群内未部署 Collector/Tempo/Loki，链路追踪演示在 compose 的 `obs` profile 中完成。

## 2. 启动 / 清理

```bash
# 先在 compose 中构建镜像（脚本只 kind load 本地 simple/* 镜像，公共镜像由节点直接拉取）
docker compose -f deploy/compose/compose.yaml build
scripts/k8s-up.sh                         # 约 5 分钟：kind → istioctl → helm prometheus → kustomize apply → 等待就绪
kubectl -n simple get pods                # 每个应用 2/2（应用 + istio-proxy 原生 sidecar），migrate Job Completed
kind delete cluster --name simple         # 清理
```

入口：前端 http://localhost:18080/ ，GraphQL http://localhost:18080/graphql ，Prometheus http://localhost:19090/

实测：
```bash
GRAPHQL_URL=http://localhost:18080/graphql scripts/smoke-graphql.sh   # → GRAPHQL SMOKE OK（下单→支付→paid、RLS、风控拒单、taskStatus）
WEB_URL=http://localhost:18080 npm --prefix services/web run e2e        # → E2E OK（无头 Chrome 走 APISIX）
```
Prometheus 活动目标全部 `up`：apisix、bff、inventory、notification、order、payment-adapter、postgres、pricing×2、promotion、
rabbitmq、recommendation、risk、istiod、kubernetes-*。

## 3. 演示 1：APISIX 网关限流与熔断

`/graphql` 路由：`limit-req`（每 IP 20 rps，突发 10）+ `limit-count`（每 IP 600 次/分钟，返回 `X-RateLimit-*` 头）
+ `limit-conn`（并发 50）+ `api-breaker`（上游连续 3 次 5xx → 熔断，最长 30s）。

```bash
# 限流：100 个请求、并发 50
seq 1 100 | xargs -P 50 -I{} curl -s -o /dev/null -w '%{http_code}\n' localhost:18080/graphql \
  -H 'content-type: application/json' -d '{"query":"{ __typename }"}' | sort | uniq -c
#   实测：27 × 200，73 × 429
curl -si localhost:18080/graphql -H 'content-type: application/json' -d '{"query":"{ __typename }"}' | grep -i x-ratelimit
#   x-ratelimit-limit: 600 / x-ratelimit-remaining: 599 / x-ratelimit-reset: 60

# 网关熔断：让 bff 没有可用实例
kubectl -n simple scale deploy/bff --replicas=0
for i in $(seq 6); do curl -s localhost:18080/graphql -H 'content-type: application/json' -d '{"query":"{ __typename }"}'; echo; done
#   实测：前 3 次 "no healthy upstream"（503，来自 sidecar），之后 3 次直接由 api-breaker 返回
#   {"errors":[{"message":"upstream circuit open","extensions":{"code":"UNAVAILABLE"}}]}（503，不再打到上游）
kubectl -n simple scale deploy/bff --replicas=1     # 恢复后半开试探成功，之后 8/8 返回 200
```
Prometheus：`sum by (code)(apisix_http_status)` 可看到 200 / 429 / 503 计数。

## 4. 演示 2：Istio 异常检测（被动熔断）+ 重试

`demos/pricing-faulty.yaml` 部署一个带 `app=pricing` 标签、对所有 gRPC 调用返回 503 的 nginx，与两个正常 pricing 一起进入负载均衡。

```bash
kubectl apply -f deploy/k8s/demos/pricing-faulty.yaml
kubectl -n simple port-forward deploy/order 18081:8080 &
for i in $(seq 20); do curl -s -X POST localhost:18081/v1/orders -H "Idempotency-Key: od-$i-$RANDOM" \
  -d '{"customer_id":"019abb00-0000-7000-8000-000000000002","items":[{"product_id":"019abb00-0000-7000-8000-000000000105","quantity":1}],"ship_to":{"lon":120.1,"lat":30.2}}' >/dev/null; done
kubectl -n simple exec deploy/order -c istio-proxy -- pilot-agent request GET stats | grep -E 'pricing.*(ejections_enforced_total|ejections_active|upstream_rq_retry)'
kubectl -n simple exec deploy/order -c istio-proxy -- pilot-agent request GET clusters | grep 'pricing' | grep -E 'health_flags|rq_error'
kubectl delete -f deploy/k8s/demos/pricing-faulty.yaml
```
实测（20 单全部成功、无一降级）：
```
outlier_detection.ejections_enforced_total: 1     # 坏实例被逐出
outlier_detection.ejections_active: 1
upstream_rq_retry: 5 / upstream_rq_retry_success: 5   # 命中坏实例的 5 次请求都在其它实例上重试成功
10.244.0.24:8001::rq_error::5  health_flags::/failed_outlier_check   # 恰好 5 次（consecutive5xxErrors: 5）后逐出
```
注意：存储函数 `order_svc.place_order` 有每客户每分钟 30 单的业务配额（`p_max_per_minute`，见 `db/migrations/0005_order.sql`），演示时每分钟每客户不要超过 30 单，否则返回 `order_quota_exceeded`。

## 5. 演示 3：VirtualService 超时 + 应用降级

`demos/pricing-slow.yaml` 部署一个“卡住”的 pricing（nginx 代理到不可路由地址 192.0.2.1）。为了让它成为唯一端点，
并区分是网格超时还是应用 deadline，临时把真 pricing 缩到 0、把 order 的 `PRICING_TIMEOUT` 调到 2s：

```bash
kubectl apply -f deploy/k8s/demos/pricing-slow.yaml
kubectl -n simple scale deploy/pricing --replicas=0
kubectl -n simple set env deploy/order PRICING_TIMEOUT=2s
# 下单（同上）→ 实测 HTTP 201，"pricing_degraded": true，耗时 0.5–1.1s（order 应用内对 Quote 有一次重试）
kubectl -n simple logs deploy/order -c istio-proxy | grep PricingService
#   {"path":"/simple.pricing.v1.PricingService/Quote","response_flags":"UT","duration":301,...}   ← VS timeout: 300ms 生效
kubectl -n simple logs deploy/order -c order | grep degrade
#   "pricing unavailable, degrade to list price" err="rpc error: code = DeadlineExceeded ..."
# 恢复
kubectl delete -f deploy/k8s/demos/pricing-slow.yaml
kubectl -n simple scale deploy/pricing --replicas=2
kubectl -n simple set env deploy/order PRICING_TIMEOUT=300ms
```
统计：`upstream_rq_timeout` 递增，`upstream_rq_retry` 也递增（perTryTimeout 150ms 到期后的重试）。

> 为什么不用 VirtualService `fault.delay` 演示超时：Envoy 的 fault 过滤器位于 router 之前，注入的延迟**不计入**路由超时。
> 实测 delay=1s 时请求耗时 ~1s 且成功（`response_flags: DI`），因此改用真实的慢上游。
> https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/fault_filter

## 6. 未验证 / 限制

- **promotion（bRPC baidu_std，纯 TCP）的 `consecutiveGatewayErrors` 异常检测**：已配置，未做故障演练（TCP 代理只能识别连接失败类错误）。
- **连接池上限（`connectionPool` → `upstream_rq_pending_overflow` / `upstream_cx_overflow`）**：已配置并已开放相应统计，未做压满演练。
- **k6 经 APISIX 压测**：未在集群中执行（会被每 IP 限流挡住，需要放宽或按 consumer 限流）；k6 压测数据来自 compose 环境。
- **集群中的链路追踪 / 日志**：未部署 Collector/Tempo/Loki，k8s 中 OTel 关闭。
- PostgreSQL / RabbitMQ 为单实例 StatefulSet，仅供演示；生产建议使用 CloudNativePG、RabbitMQ Cluster Operator。
