# 架构：服务清单、数据归属与服务间协作

本仓库是**单仓多服务**（monorepo）：每个服务在 `services/<name>/` 里自包含（代码、依赖清单、Dockerfile、迁移、
K8S 清单、告警、测试、README、独立 CI），服务之间只通过 [contracts/](../contracts/README.md)（proto + 事件 JSON Schema）
协作；平台层（`platform/`、`deploy/`）提供各服务共用的库、数据库设施与运行环境。

## 目录（两层）

```
simple/
├── contracts/            服务间契约（唯一的跨服务依赖）
│   ├── proto/            gRPC / bRPC 接口（buf lint + buf breaking）
│   ├── gen/go/           生成的 Go 代码（独立 module simple/contracts）
│   ├── events/           异步事件 JSON Schema、样例、check.py
│   └── ci.sh             契约 CI（.github/workflows/contracts.yml）
├── platform/             平台层（被服务引用，不含业务）
│   ├── go/               Go 公共库 simple/platform：日志、DB、AMQP、Kafka、Redis、追踪、运维 HTTP、优雅停机
│   ├── cpp/              C++ 基础镜像（bRPC + opentelemetry-cpp）与共用 CMake / OTel 封装
│   └── db/               平台迁移（扩展、角色、catalog、ops）、按 owner 的迁移执行器、维护进程、PG/Patroni 镜像、迁移与边界测试
├── services/             每个服务一个目录，可单独构建、测试、部署
│   ├── order/            Go：下单编排、outbox relay（RabbitMQ + Kafka）
│   ├── inventory/        Go：库存预占 / 释放 / 可售量
│   ├── analytics/        Go：Kafka 消费，订单事件日聚合
│   ├── pricing/          C++ bRPC：计价
│   ├── promotion/        C++ bRPC：促销规则
│   ├── risk/             C++ bRPC：规则风控
│   ├── recommendation/   C++ bRPC：相似商品（pgvector）
│   ├── payment-adapter/  C23：支付回调验签 + outbox relay
│   ├── notification/     Python：订单通知（inbox 幂等）
│   ├── bff/              Node.js / TypeScript：GraphQL 聚合
│   └── web/              React：前端
├── deploy/               运行环境（平台层）
│   ├── compose/          docker compose：数据层集群、可观测性、各服务（构建上下文指向 services/<name>）
│   ├── k8s/              kind + Istio + APISIX + Prometheus；base 引用各 services/<name>/deploy
│   └── alert-sink/       本地告警 webhook 接收端
├── e2e/                  跨服务测试：冒烟、GraphQL、浏览器、事件契约实测、链路、压测（k6）、数据集、对账、演练
├── scripts/              一键脚本（compose-up、k8s-up、gen-secrets、备份、线程转储…）；ci/ 是整仓 CI
├── docs/                 本文、PLAN、VERSIONS、runbooks/
└── .github/workflows/    ci.yml（整仓集成门禁）+ svc-<name>.yml / contracts.yml / platform.yml（路径过滤）
```

## 服务清单

| 服务 | 语言 | 提供 | 同步调用 | 发布事件 | 消费事件 | 拥有的数据（schema / 登录角色） |
|---|---|---|---|---|---|---|
| [order](../services/order/README.md) | Go | gRPC OrderService、HTTP `/v1/orders` | risk、pricing、inventory | `order.created` `order.paid` `order.cancelled` | `payment.succeeded` `payment.failed` | `order_svc` |
| [inventory](../services/inventory/README.md) | Go | gRPC InventoryService | — | — | `order.created` `order.cancelled` | `inventory_svc` |
| [analytics](../services/analytics/README.md) | Go | —（只有运维端点） | — | — | Kafka `simple.order-events` | `analytics_svc` |
| [pricing](../services/pricing/README.md) | C++ | PricingService | promotion | — | — | 无（`pricing_svc` 角色仅 catalog 只读） |
| [promotion](../services/promotion/README.md) | C++ | PromotionService | — | — | — | 无 |
| [risk](../services/risk/README.md) | C++ | RiskService | — | — | — | 无 |
| [recommendation](../services/recommendation/README.md) | C++ | RecommendationService | PostgreSQL（`catalog.similar_products`） | — | — | 无（`recommendation_svc`） |
| [payment-adapter](../services/payment-adapter/README.md) | C | HTTP `/v1/payments/callback` | — | `payment.succeeded` `payment.failed` | — | `payment_svc` |
| [notification](../services/notification/README.md) | Python | — | — | — | `order.*` | `notification_svc` |
| [bff](../services/bff/README.md) | Node/TS | GraphQL `/graphql` | order、inventory、recommendation、payment-adapter（模拟支付） | — | — | 无（`bff_reader`：catalog 与 ops 状态视图只读） |
| [web](../services/web/README.md) | React | 前端页面 | bff | — | — | 无 |
| platform/db/maintenance | Go | — | — | — | — | 无（`maintenance_svc`：执行 `ops.run_retention`） |

### 同步调用

```mermaid
flowchart LR
  web[web<br/>React] -->|GraphQL| bff[bff<br/>Node/TS]
  bff -->|gRPC| order[order<br/>Go]
  bff -->|gRPC GetAvailability| inventory[inventory<br/>Go]
  bff -->|gRPC| recommendation[recommendation<br/>C++]
  bff -.->|HTTP 模拟支付| payment[payment-adapter<br/>C]
  order -->|gRPC Check| risk[risk<br/>C++]
  order -->|gRPC Quote| pricing[pricing<br/>C++]
  order -->|gRPC Reserve| inventory
  pricing -->|baidu_std| promotion[promotion<br/>C++]
```

每条边都有超时与降级（见各服务 README）：risk / pricing / promotion / recommendation / inventory（可售量）失败时降级，
inventory `Reserve` 失败时下单失败（不能超卖）。

### 异步事件

```mermaid
flowchart LR
  order[order] -->|outbox → RabbitMQ simple.events| q1[(inventory.order-events)]
  order -->|outbox → RabbitMQ| q2[(notification.order-events)]
  order -->|outbox → Kafka simple.order-events| k[(Kafka)]
  payment[payment-adapter] -->|outbox → RabbitMQ| q3[(order.payment-events)]
  q1 --> inventory[inventory]
  q2 --> notification[notification]
  k --> analytics[analytics]
  q3 --> order
```

发布方与业务写入同一事务写 outbox，relay 投递（至少一次）；消费方用 inbox（消息 id 去重）保证幂等。
负载格式由 [contracts/events](../contracts/README.md#异步事件) 定义，`e2e/verify-events.sh` 用运行环境中真实的 outbox 负载校验。

## 数据归属

一个 PostgreSQL 集群，**每个服务一个 schema 与一个登录角色**，服务只能访问自己的 schema 与平台 schema：

| schema | owner | 内容 | 其他服务的访问方式 |
|---|---|---|---|
| `order_svc` | order | 订单、明细、状态历史、outbox / 归档、inbox | order gRPC（`GetOrder` / `ListCustomerOrders` / `GetOrderTimeline`）、事件 |
| `inventory_svc` | inventory | 仓库、库存、预占、inbox | inventory gRPC（`Reserve` / `Release` / `GetStock` / `GetAvailability`）、事件 |
| `payment_svc` | payment-adapter | 支付记录、outbox / 归档 | 事件 |
| `notification_svc` | notification | 通知记录、inbox | 无 |
| `analytics_svc` | analytics | 日聚合、inbox | 无 |
| `catalog` | 平台 | 商品、类目、客户（参考数据，只读发布）、`similar_products` | 只读授权；服务表可以外键指向 catalog |
| `ops` | 平台 | 任务记录、分区工具、outbox / inbox / 分区**注册表**、按注册表动态汇总的状态视图、`run_retention` | 服务在自己的迁移里注册表名；平台代码只用 regclass，不写服务表名 |

规则由 [platform/db/boundary-check.sql](../platform/db/boundary-check.sql) 在迁移测试里强制：跨 schema 外键只能指向
catalog；视图、函数正文不能引用其他服务的 schema（平台对象不能引用任何服务 schema）；服务角色不能拿到其他服务 schema 的权限；
RLS 策略只面向本服务与平台角色。

### 拆分前发现的耦合与处理

旧结构（提交 5df55ab）在 `boundary-check.sql` 下有 25 条违规（函数正文 7、授权 8、RLS 策略 2、视图 8），分为以下几类，全部消除（新库与升级后的库均为 0 条）：

| 耦合 | 处理 |
|---|---|
| BFF 用 `bff_reader` 直接读 `order_svc.orders` / `order_items`（RLS 策略 `orders_bff_own`）与 SECURITY DEFINER 函数 `order_svc.order_timeline` | order 新增 gRPC `ListCustomerOrders` / `GetOrderTimeline`（归属校验在 order 内）；order 0028 收回授权、删除策略与函数 |
| BFF 读平台视图 `ops.v_product_available`，该视图直接读 `inventory_svc.stock` | inventory 新增 gRPC `GetAvailability`（批量，≤200 个 id）；BFF 同一 tick 合并请求、失败降级为 0 并告警（`BffInventoryDegraded`）；platform 0028 删除视图 |
| 平台视图 `ops.v_outbox_status` / `v_inbox_status` / `v_stock_levels` 写死各服务表 | 改为读注册表 `ops.outbox_registry` / `inbox_registry` 动态汇总（`ops.outbox_status()` / `inbox_status()`）；`v_stock_levels` 移到 `inventory_svc` |
| 平台保留过程 `ops.run_retention` 写死各服务表，且由 order 服务进程执行（order 拥有了平台职责） | 改为注册表驱动；由平台维护进程 `platform/db/maintenance`（角色 `maintenance_svc`，advisory lock 保证单实例）执行；order 的执行权收回 |
| outbox 归档表 `ops.outbox_archive` / `ops.payment_outbox_archive` 在平台 schema，归档过程 `ops.archive_published_outbox*` 读写 order 表 | 归档表连同月分区移到 `order_svc.outbox_archive` / `payment_svc.outbox_archive`（`ALTER TABLE … SET SCHEMA`，数据不搬），过程移到 owner schema |
| `report.mv_daily_sales` 读 order 表，无人使用 | 删除（运营统计由 analytics 提供） |
| `notification_svc` 有 `order_svc.orders` / `order_items` 的 SELECT 与 RLS 策略 `orders_service_all`，以及 `catalog.customers` 的列授权，但代码从不读（只用事件负载） | order 0027 收回授权并从 RLS 策略中去掉；platform 0027 收回 catalog 授权 |
| K8S 清单、HPA / PDB、网格策略、告警集中在 `deploy/` 的大文件里，改一个服务要动共享文件 | 拆到 `services/<name>/deploy/`（渲染结果与拆分前逐字节相同）；服务告警各带 promtool 单测 |

## 迁移

详见 [platform/db/migrate/README.md](../platform/db/migrate/README.md)。要点：

- 每个 owner 一个迁移目录与独立账本 `<schema>.schema_migrations`（平台为 `ops.schema_migrations`）。
- **0001–0026 冻结为基线**：按 owner 拆分自旧的单目录迁移，文件名保留旧版本号；全新库按旧的全局顺序执行；
  旧库（`public.schema_migrations` 有全部 26 条）只登记、不重跑；只跑了部分旧迁移的库被拒绝。
- **0027 起各 owner 独立编号**；服务迁移依赖平台对象时声明 `-- requires: platform/<版本>`。
- 每个文件与账本记录在同一事务；账本记录 sha256，已执行文件被改会报错。
- 测试 [platform/db/test-migrations.sh](../platform/db/test-migrations.sh)：基线 == 旧迁移结果（`pg_dump --schema-only` + 角色）、
  全新库 == 旧库升级结果、重复执行无操作、旧执行器在新库上空操作、半旧库拒绝、边界检查（旧库报 25 条、新库 0 条）。

## 服务间协作（独立开发的规则）

1. **接口变更走契约**：改 `contracts/proto` 必须通过 `buf breaking`（只加字段 / RPC，不删不改号）；事件 schema 同样只加可选字段，
   schema 允许额外字段，所以生产者先发、消费者后用，互不阻塞。契约变化会触发所有依赖它的服务 CI（路径过滤包含 `contracts/**`）。
2. **扩展 / 收缩（expand / contract）**：替换读路径时先上线新接口与使用它的代码（0027），再删旧对象（0028）。
   本仓库为演示放在同一次发布；生产环境应把收缩迁移放到下一次发布（旧版本 Pod 全部下线之后）。
   参考 https://martinfowler.com/bliki/ParallelChange.html
3. **数据只经 owner 访问**：不跨 schema 读写；需要别的服务的数据就加 RPC 或订阅事件。
4. **独立构建与测试**：`services/<name>/ci.sh` 只依赖 docker，构建上下文只有本服务目录加显式声明的命名上下文
   （`contracts`、`platform-go`、`platform-cpp`，见各 Dockerfile 的 `--build-context`）；有数据库的 Go 服务另有 `ci.sh it`，
   在临时 PostgreSQL 上跑全部迁移后**以本服务角色**执行集成测试（权限不足会直接失败）。
5. **降级与告警**：每条同步依赖都有超时与降级路径及对应指标 / 告警，一个下游不可用不会拖垮调用方。

## CI

| 工作流 | 触发路径 | 内容 |
|---|---|---|
| `svc-<name>.yml` ×11 | 本服务目录 + 其依赖（contracts / platform / 迁移） | `services/<name>/ci.sh lint / test / it / build` |
| `contracts.yml` | `contracts/**` | buf lint、buf breaking（对比基线提交）、生成代码一致、事件 schema 自检 |
| `platform.yml` | `platform/go/**`、`platform/db/**`、`services/*/migrations/**` | 平台 Go 库、维护进程、迁移测试 |
| `ci.yml` | 全部 | 整仓门禁：`scripts/ci/lint.sh`、`check-alerts.sh`、`unit.sh`、`compose-smoke.sh --fresh` |

测试分层：服务单元 / 组件测试（各 `ci.sh test`）→ 服务数据库集成测试（`ci.sh it`）→ 契约（buf、事件 schema）→
整套环境冒烟（REST、GraphQL、浏览器、事件负载、链路）→ K8S 部署与压测（`scripts/k8s-up.sh`、`e2e/loadtest`、对账）。
