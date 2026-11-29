# bff

面向 web 的 GraphQL 聚合层：商品目录（平台 catalog 只读）、下单、我的订单、订单时间线、相似商品、任务状态。身份来自 `x-customer-id`。

- 语言 / 依赖：Node.js 26 / TypeScript 7（graphql-yoga、@grpc/grpc-js、pg、ioredis）
- 独立 CI：[`.github/workflows/svc-bff.yml`](../../.github/workflows/svc-bff.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | GraphQL `POST /graphql`、`/healthz` `/readyz` `/metrics`，:4000 |
| 同步调用 | order gRPC（`PlaceOrder` / `GetOrder` / `ListCustomerOrders` / `GetOrderTimeline`）<br>inventory gRPC `GetAvailability`（同一 tick 内合并批量请求；失败按 0 返回并计 `bff_degraded_total{reason="inventory_unavailable"}`）<br>recommendation gRPC（失败返回 `[]`）<br>payment-adapter HTTP（仅模拟支付开关打开时） |
| 事件 | 无 |
| 数据 | 不拥有业务数据；角色 `bff_reader` 只读 `catalog` 与 `ops` 状态视图。Redis 商品缓存（不缓存可售量） |
| 配置 | `PORT` `DATABASE_URL` `PG_POOL_MAX` `ORDER_ADDR` `INVENTORY_ADDR` `RECOMMENDATION_ADDR` 与各 `*_TIMEOUT_MS`、`REDIS_ADDRS` `REDIS_PASSWORD` `CACHE_TTL_SECONDS` `PAYMENT_ADAPTER_URL` `PAYMENT_SIMULATOR` `PAYMENT_HMAC_SECRET` `SHUTDOWN_DRAIN_MS` `PROTO_DIR` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/bff/ci.sh lint     # 静态检查
services/bff/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/bff/ci.sh build    # 镜像 simple/bff:dev
services/bff/ci.sh          # 以上全部（= .github/workflows/svc-bff.yml）
docker compose -f deploy/compose/compose.yaml up -d --build bff   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`bff.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
| `deploy/alerts.{compose,k8s}.yml` | 本服务告警规则及 `promtool test rules` 单测（`scripts/ci/check-alerts.sh`） |
