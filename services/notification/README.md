# notification

消费订单事件并记录通知（示例中不真正发短信 / 邮件），inbox 保证幂等；超过投递次数进 DLQ。

- 语言 / 依赖：Python 3.15（aio-pika、psycopg 3、OpenTelemetry）
- 独立 CI：[`.github/workflows/svc-notification.yml`](../../.github/workflows/svc-notification.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | `/healthz` `/readyz` `/metrics`，:8080 |
| 同步调用 | 无 |
| 事件 | 消费 `order.created` / `order.paid` / `order.cancelled`（队列 `notification.order-events`，quorum + `x-delivery-limit=5` → `notification.order-events.dlq`） |
| 数据 | `notification_svc`：notifications、inbox；角色 `notification_svc` |
| 配置 | `DATABASE_URL` `AMQP_URL` `AMQP_CONNECT_TIMEOUT_SECONDS` `PREFETCH` `HTTP_PORT` `SHUTDOWN_TIMEOUT_SECONDS` `LOG_LEVEL`（见 `notification/main.py`） |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/notification/ci.sh lint     # 静态检查
services/notification/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/notification/ci.sh build    # 镜像 simple/notification:dev
services/notification/ci.sh          # 以上全部（= .github/workflows/svc-notification.yml）
docker compose -f deploy/compose/compose.yaml up -d --build notification   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`notification.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `migrations/` | 本服务 schema 的迁移，独立账本 `notification_svc.schema_migrations`（[迁移方案](../../docs/architecture.md#迁移)） |
