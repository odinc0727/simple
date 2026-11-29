# payment-adapter

支付渠道回调入口：HMAC-SHA256 验签、按 provider_txn_id 幂等记录支付、写 outbox；自带 relay 投递 RabbitMQ。

- 语言 / 依赖：C23（libmicrohttpd、libpq、librabbitmq、OpenSSL）
- 独立 CI：[`.github/workflows/svc-payment-adapter.yml`](../../.github/workflows/svc-payment-adapter.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | HTTP `POST /v1/payments/callback`、`/healthz` `/readyz` `/metrics`，:8080 |
| 同步调用 | 无同步下游 |
| 事件 | 发布 `payment.succeeded` / `payment.failed`（RabbitMQ `simple.events`） |
| 数据 | `payment_svc`：payments、outbox / outbox_archive（自有归档）；角色 `payment_svc` |
| 配置 | `DATABASE_URL` `AMQP_HOST` `AMQP_PORT` `AMQP_USER` `AMQP_PASS` `PAYMENT_HMAC_SECRET` `HTTP_PORT` `RELAY_INTERVAL_MS` `OTEL_SDK_DISABLED`（见 `src/main.c`） |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/payment-adapter/ci.sh lint     # 静态检查
services/payment-adapter/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/payment-adapter/ci.sh build    # 镜像 simple/payment-adapter:dev
services/payment-adapter/ci.sh          # 以上全部（= .github/workflows/svc-payment-adapter.yml）
docker compose -f deploy/compose/compose.yaml up -d --build payment-adapter   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`payment-adapter.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
| `migrations/` | 本服务 schema 的迁移，独立账本 `payment_svc.schema_migrations`（[迁移方案](../../docs/architecture.md#迁移)） |
