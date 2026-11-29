# order

下单编排：风控 → 计价 → 库存预占 → 写订单与 outbox（同一事务，`order_svc.place_order`）；outbox relay 投递 RabbitMQ 与 Kafka；消费支付结果推进订单状态。

- 语言 / 依赖：Go 1.27（gRPC-Go、pgx、amqp091、franz-go）
- 独立 CI：[`.github/workflows/svc-order.yml`](../../.github/workflows/svc-order.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | gRPC `simple.order.v1.OrderService`（`PlaceOrder` / `GetOrder` / `ListCustomerOrders` / `GetOrderTimeline`）：[order.proto](../../contracts/proto/simple/order/v1/order.proto)，:9090<br>HTTP `POST /v1/orders`（JSON 网关，幂等键 `Idempotency-Key`）、`/healthz` `/readyz` `/metrics`，:8080 |
| 同步调用 | risk `Check`（150ms 超时，失败拒单前降级放行，`order_degraded_total{reason="risk_unavailable"}`）<br>pricing `Quote`（300ms，失败按原价 `pricing_degraded=true`）<br>inventory `Reserve`（2s，失败下单失败；以 order_id 幂等） |
| 事件 | 发布 `order.created` / `order.paid` / `order.cancelled`（RabbitMQ `simple.events` + Kafka `simple.order-events`）；消费 `payment.succeeded` / `payment.failed`（队列 `order.payment-events`，inbox 去重） |
| 数据 | `order_svc`：orders、order_items、order_status_history（时间线）、outbox / outbox_archive（自有归档，注册到 `ops.outbox_registry`）、inbox；幂等键为 orders 的 `(customer_id, idempotency_key)` 唯一约束（Redis 只做前置缓存）；角色 `order_svc` |
| 配置 | `GRPC_ADDR` `HTTP_ADDR` `DATABASE_URL` `AMQP_URL` `KAFKA_BROKERS`（空=不启用 Kafka relay） `REDIS_ADDRS`（空=幂等键只走数据库） `RISK_ADDR` `PRICING_ADDR` `INVENTORY_ADDR` 与各自 `*_TIMEOUT`、`RELAY_INTERVAL` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/order/ci.sh lint     # 静态检查
services/order/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/order/ci.sh it       # 集成测试：临时 PostgreSQL 跑完全部迁移，以 order_svc 角色执行
services/order/ci.sh build    # 镜像 simple/order:dev
services/order/ci.sh          # 以上全部（= .github/workflows/svc-order.yml）
docker compose -f deploy/compose/compose.yaml up -d --build order   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`order.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
| `deploy/alerts.{compose,k8s}.yml` | 本服务告警规则及 `promtool test rules` 单测（`scripts/ci/check-alerts.sh`） |
| `migrations/` | 本服务 schema 的迁移，独立账本 `order_svc.schema_migrations`（[迁移方案](../../docs/architecture.md#迁移)） |
