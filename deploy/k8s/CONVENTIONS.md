# Kubernetes 清单约定（平台层）

服务自有的清单在 `services/<name>/deploy/`（Deployment / Service / HPA / PDB）与 `services/<name>/deploy/mesh/`
（DestinationRule / HTTPRoute），平台层只负责把它们组装起来：

| 平台入口 | 引用 |
|---|---|
| [`base/kustomization.yaml`](base/kustomization.yaml) | 数据层与平台进程（`base/infra/`）+ 每个 `services/<name>/deploy` |
| [`mesh/kustomization.yaml`](mesh/kustomization.yaml) | 全局 mTLS（`peer-authentication.yaml`）+ 每个 `services/<name>/deploy/mesh` |
| [`components/kafka-analytics`](components/kafka-analytics/kustomization.yaml) | `services/analytics/deploy` + 给 order 打开 Kafka relay |
| [`monitoring/kustomization.yaml`](monitoring/kustomization.yaml) | 平台告警 `monitoring/alerts.yml` + 每个服务的 `services/<name>/deploy/alerts.k8s.yml` |

新增一个服务：在 `services/<name>/deploy/` 写好 `kustomization.yaml`，再在上面的平台入口各加一行引用。
下面是拆分前写在各平台清单文件头部的通用说明（取值理由、实测结论），原样保留，服务清单的注释指向这里。

## HPA

```text
HorizontalPodAutoscaler（autoscaling/v2）：所有无状态应用按 CPU 扩缩容
  https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/
  数据来源 metrics-server（scripts/k8s-up.sh 安装）→ Metrics API（metrics.k8s.io）
    https://github.com/kubernetes-sigs/metrics-server
指标用 ContainerResource（只看业务容器，GA 于 Kubernetes 1.30）：Pod 里还有 Istio sidecar，
  用 Resource（整个 Pod）时 sidecar 的 CPU 会把利用率拉低或抬高，扩缩容就不再反映业务本身。
  https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#container-resource-metrics
目标 averageUtilization 80：相对容器的 CPU request（各 Deployment 里是 50m），即每副本平均超过 40m 时扩容。
副本上限：kind 的 4 个节点共用 box 的 8 CPU / 15 GB，一个应用副本 + sidecar 约 200–300 MiB，上限按内存余量取 3（pricing 4）。
缩容：稳定窗口 180s（默认 300s），扩容不设窗口（默认 0），避免压测结束后过早缩容又立刻扩回来。
  https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#configurable-scaling-behavior
被 HPA 管理的 Deployment 不写 spec.replicas：否则每次 kubectl apply 都会把副本数重置回清单里的值，和 HPA 互相覆盖。
  https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/#migrating-deployments-and-statefulsets-to-horizontal-autoscaling
不配 HPA 的：analytics（Kafka 消费组，并行度上限是分区数 6，应按消费延迟扩缩容，见 docs/PLAN.md「后续」KEDA）、
  postgres-exporter（单实例抓取，多副本会重复上报）、数据层（Operator 管理的有状态集群）。
```

## PDB

```text
PodDisruptionBudget：限制“自愿中断”（kubectl drain、节点升级、集群自动缩容）同时驱逐的 Pod 数
  https://kubernetes.io/docs/concepts/workloads/pods/disruptions/
  https://kubernetes.io/docs/tasks/run-application/configure-pdb/
只为多副本工作负载设置：pricing（2 副本）保证驱逐时至少 1 个在服务。
单副本应用不设 PDB：minAvailable: 1 会让 drain 永远卡住，maxUnavailable: 1 又等于没有保护；
  单副本的可用性靠扩副本解决（kind 在单机上内存有限，见 docs/middleware.md「资源」）。
数据层 3 节点集群各自的 PDB 与工作负载放在一起：
  PostgreSQL：CNPG 自动创建（spec.enablePDB，主库 / 副本各一个），postgres-cluster.yaml
  RabbitMQ：  rabbitmq.yaml（maxUnavailable: 1，保持 quorum 多数派）
  Redis：     redis.yaml（maxUnavailable: 1）
  Kafka：     Strimzi 自动创建（spec.kafka.template.podDisruptionBudget，默认 maxUnavailable: 1）
```

## DestinationRule

```text
DestinationRule：连接池（舱壁）+ 异常检测（熔断 / 实例剔除）+ 负载均衡
  https://istio.io/latest/docs/reference/config/networking/destination-rule/
  熔断任务示例：https://istio.io/latest/docs/tasks/traffic-management/circuit-breaking/
说明：gRPC 的错误状态在 Envoy 中映射为 HTTP 状态参与 consecutive5xxErrors 统计；
      TCP 服务（promotion）用 consecutiveGatewayErrors（连接失败 / 超时）。
```

## HTTPRoute

```text
网格内路由（东西向）：Gateway API GAMMA —— HTTPRoute 的 parentRef 指向 Service（而不是 Gateway）
  取代原来的 Istio VirtualService（已删除，避免两套路由同时生效）。
  GAMMA（网格中的 Gateway API）：https://gateway-api.sigs.k8s.io/docs/mesh/mesh-overview/
  Istio 的网格 HTTPRoute：       https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/#mesh-traffic
  HTTPRoute 规范（v1.7.0）：     https://gateway-api.sigs.k8s.io/reference/api-spec/1.7/spec/
  超时（GEP-1742）：             https://gateway-api.sigs.k8s.io/geps/gep-1742/
  重试（GEP-1731，v1.7.0 进入 standard 通道）：https://gateway-api.sigs.k8s.io/geps/gep-1731/
    发布说明：https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0

为什么 gRPC 服务（pricing / risk / recommendation / inventory / order 的 grpc 端口）也用 HTTPRoute 而不是 GRPCRoute：
  Gateway API v1.7.0 的 GRPCRoute 规则只有 matches / filters / backendRefs / name（experimental 通道多一个
  sessionPersistence），没有 timeouts 与 retry 字段；Istio 1.32.0 的转换代码 convertGRPCRoute 也不生成超时 / 重试
  （https://github.com/istio/istio/blob/1.32.0/pilot/pkg/config/kube/gateway/conversion.go）。
  用 GRPCRoute 就会丢掉原 VirtualService 里的超时与重试。gRPC 本身是 HTTP/2 上的 POST，HTTPRoute 挂在
  appProtocol: grpc 的端口上完全可用（Istio 把两者都转换成同一种 Envoy HTTP 路由），实测见 deploy/k8s/README.md。
  bRPC 的 pricing / risk 在同一端口上同时说 gRPC（h2）与 HTTP/1.1，Service 端口声明为 grpc，Envoy 按 HTTP/2 处理。
  promotion 是 bRPC baidu_std 私有协议（Service 端口 tcp-brpc，appProtocol: tcp），Envoy 只能做 TCP 代理，
  原来也没有 VirtualService，这里不为它写路由（TCPRoute 在 v1.7.0 已进入 standard，但没有需要表达的路由规则）。

Istio 1.32 把 HTTPRoute 字段翻译成 Envoy 路由的方式（源码同上 convertHTTPRoute，已在 kind 上用 istioctl proxy-config 核对）：
  timeouts.request         → 路由总超时（含所有重试），等于原 VS timeout
  timeouts.backendRequest  → 配了 retry 时为每次尝试的超时（perTryTimeout），等于原 VS retries.perTryTimeout
  retry.attempts           → 重试次数（不含首次请求），等于原 VS retries.attempts
  retry 一旦出现，retryOn 固定为 connect-failure,refused-stream,unavailable,cancelled（再加 retry.codes 中的 HTTP 状态码）
    —— Gateway API 语义是"只重试后端没有处理的请求"：连接失败、拒绝流，以及 gRPC UNAVAILABLE / CANCELLED。
  与原 VirtualService 的差异（无法用 Gateway API 表达，已评估可接受）：
    - pricing / recommendation 原来还有 retryOn reset。Envoy 把"单次尝试超时（perTryTimeout）"当作 reset 处理，
      所以原配置的效果是"150ms（100ms）没回就换一个实例再试一次，总共不超过 300ms（200ms）"。Gateway API 的 retryOn
      里没有 reset，单次尝试超时后不会再重试：如果照搬 backendRequest 150ms，总预算会被砍成 150ms
      （kind 上实测：慢 pricing 时 order sidecar 访问日志 UT、duration≈150ms、upstream_rq_retry 不增长）。
      因此这两条路由的 backendRequest 设为与 request 相同，保住原来的总超时预算，放弃"超时换实例重试"；
      两者都是只读调用，order 对 Quote 有应用内重试并降级为原价，bff 对相似推荐降级为空列表。
      risk / inventory / order / bff 原来就没有 reset，单次尝试超时即结束，行为与原来一致。
    - 所有服务都多了 cancelled；bff 多了 unavailable / cancelled，但这两项只看 gRPC 响应的 grpc-status，
      bff 是 HTTP（GraphQL）服务，不会触发
  重试原则不变：不按 5xx 状态码重试（不配 codes），超时后不重试非幂等写；PlaceOrder 带幂等键、Reserve 以 order_id 幂等。
  网格超时 ≥ 应用侧 deadline，应用 deadline 仍是第一道防线（应用 gRPC 客户端也对 UNAVAILABLE 重试，两层重试会放大流量：
  生产中二选一，或把应用侧 maxAttempts 调为 1）。

保留在 Istio 资源里的能力（Gateway API 没有对应字段）：DestinationRule 的连接池（舱壁）、outlierDetection（异常检测 /
  被动熔断）、负载均衡算法 —— 见各服务的 services/<name>/deploy/mesh/destination-rule.yaml；mTLS STRICT —— 见 deploy/k8s/mesh/peer-authentication.yaml。
权重分流：原 VirtualService 没有按权重分流的规则，所以没有要平移的内容；需要时在 backendRefs 里给不同 Service 设 weight
  （Gateway API 按 Service 分流，不再有 DestinationRule subset）：https://gateway-api.sigs.k8s.io/guides/traffic-splitting/
单端口 Service 的 parentRefs 不写 port：路由作用于该 Service 的全部端口（与原 VirtualService 按 host 生效一致）；
  双端口的 inventory / order 按端口拆分（见下方说明），两个端口仍都受约束。backendRefs 指回同一个 Service 的对应端口。
```
