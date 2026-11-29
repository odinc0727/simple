# inventory

库存预占 / 释放（`SELECT … FOR UPDATE SKIP LOCKED`，以 order_id 幂等），过期预占回收，可售量查询。

- 语言 / 依赖：Go 1.27（gRPC-Go、pgx、amqp091）
- 独立 CI：[`.github/workflows/svc-inventory.yml`](../../.github/workflows/svc-inventory.yml)（路径过滤，只在本服务或其依赖变化时运行）

## 接口与依赖

| | |
|---|---|
| 提供 | gRPC `simple.inventory.v1.InventoryService`（`Reserve` / `Release` / `GetStock` / `GetAvailability`）：[inventory.proto](../../contracts/proto/simple/inventory/v1/inventory.proto)，:9090<br>`/healthz` `/readyz` `/metrics`，:8080 |
| 同步调用 | 无同步下游 |
| 事件 | 消费 `order.created`（确认预占）/ `order.cancelled`（释放）——队列 `inventory.order-events`，inbox 去重 |
| 数据 | `inventory_svc`：warehouses、stock、reservations、inbox；角色 `inventory_svc`。商品主数据只读引用平台 `catalog.products` |
| 配置 | `GRPC_ADDR` `HTTP_ADDR` `DATABASE_URL` `AMQP_URL` `EXPIRY_INTERVAL` |

服务间只通过 [contracts/](../../contracts/README.md) 里的 proto 与事件 JSON Schema 交互；不读其他服务的 schema
（`platform/db/boundary-check.sql` 在迁移测试中检查）。整体关系见 [docs/architecture.md](../../docs/architecture.md)。

## 开发

```bash
services/inventory/ci.sh lint     # 静态检查
services/inventory/ci.sh test     # 单元 / 组件测试（不依赖其他服务）
services/inventory/ci.sh it       # 集成测试：临时 PostgreSQL 跑完全部迁移，以 inventory_svc 角色执行
services/inventory/ci.sh build    # 镜像 simple/inventory:dev
services/inventory/ci.sh          # 以上全部（= .github/workflows/svc-inventory.yml）
docker compose -f deploy/compose/compose.yaml up -d --build inventory   # 在整套环境里只重建本服务
```

## 目录

| 路径 | 内容 |
|---|---|
| `deploy/` | K8S Deployment / Service（`inventory.yaml`）、HPA / PDB（`scaling.yaml`）、`kustomization.yaml`；由 [deploy/k8s/base](../../deploy/k8s/base/kustomization.yaml) 引用 |
| `deploy/mesh/` | Istio DestinationRule、Gateway API HTTPRoute（[约定](../../deploy/k8s/CONVENTIONS.md)） |
| `migrations/` | 本服务 schema 的迁移，独立账本 `inventory_svc.schema_migrations`（[迁移方案](../../docs/architecture.md#迁移)） |
