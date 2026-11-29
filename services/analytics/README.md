# analytics

Kafka 消费组：订单事件按天聚合（`analytics_svc.order_events_daily`），event_id 去重（同批与跨批回放都幂等）。

- 语言 / 依赖：Go 1.27（franz-go、pgx）
- 独立 CI：[`.github/workflows/svc-analytics.yml`](../../.github/workflows/svc-analytics.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | `/healthz` `/readyz` `/metrics`，:8080（无业务 API） |
| 同步调用 | 无 |
| 事件 | 消费 Kafka `simple.order-events`（消费组 `analytics`）：`order.created` / `order.paid` / `order.cancelled` |
| 数据 | `analytics_svc`：order_events_daily、inbox（注册到 `ops.inbox_registry`）；角色 `analytics_svc` |
| 配置 | `HTTP_ADDR` `DATABASE_URL` `KAFKA_BROKERS` `KAFKA_GROUP` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/analytics/ci.sh lint     # 静态检查
services/analytics/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/analytics/ci.sh it       # 集成测试：临时 PostgreSQL 跑完全部迁移，以 analytics_svc 角色执行
services/analytics/ci.sh build    # 镜像 simple/analytics:dev
services/analytics/ci.sh          # 以上全部（= .github/workflows/svc-analytics.yml）
docker compose -f deploy/compose/compose.yaml up -d --build analytics   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`analytics.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `migrations/` | 本服务 schema 的迁移，独立账本 `analytics_svc.schema_migrations`（[迁移方案](../../docs/architecture.md#迁移)） |
