# simple —— 多语言电商订单微服务示例：开发计划

> 状态：持续更新。本文是项目的“总设计 + 路线图”，所有实现以此为准。
> 版本信息与来源见 [VERSIONS.md](./VERSIONS.md)；运行方式见根目录 [README.md](../README.md)。

## 0. 约束（来自需求方，优先级最高）

| # | 约束 | 落地方式 |
|---|---|---|
| 1 | 所有组件用 Docker 部署，**不干扰宿主机环境** | 开发期 `docker compose`；集群期 `kind`（K8S 节点本身也是容器）。宿主机只需要一个容器运行时，不安装任何语言工具链 / 数据库 / MQ |
| 2 | 后端语言只用 **Go、C++、C、Python**；前端与 BFF 用 **Node.js + TypeScript**，前端框架只用 **React** | 见 §2 服务拆分 |
| 3 | 所有技术栈使用**当前最新稳定版**，语言使用最新语法 | Go 1.27、C++26（`-std=c++26`；bRPC 服务用 GCC 15.3，原因见 VERSIONS.md）、C23（`-std=c23`）、Python 3.15、TypeScript 7、React 19；逐项来源见 VERSIONS.md |
| 4 | 服务间通信：gRPC + 百度 bRPC（C++ 多个服务使用 bRPC） | 见 §3 通信矩阵 |
| 5 | 数据库只用 PostgreSQL（最新版），充分使用其高级特性；主键统一 **UUIDv7** | PostgreSQL 19 + `uuidv7()`（PG18 起内置）；见 §4 |
| 6 | MQ 先用 RabbitMQ，后续引入 Kafka | 本地消息表（Transactional Outbox）+ 消费端 Inbox 幂等；Kafka 作为第 8 阶段 |
| 7 | 服务网格 Istio，网关 APISIX，监控 Prometheus；熔断、降级、限流 | 见 §5、§6 |
| 8 | 可压测、可线程转储、可观察任务状态、可观测性充分；可用性优先 | 见 §6、§7 |
| 9 | 注释与文档详尽，并附官方文档地址 | 每个文件头部写“作用 / 参考文档”；VERSIONS.md 汇总 |

## 1. 业务场景：电商下单履约

```
用户(React) ──GraphQL──▶ BFF(Node/TS) ──gRPC──▶ order(Go)
                                              │  ├─gRPC──▶ inventory(Go)         预占库存
                                              │  └─gRPC──▶ pricing(C++ bRPC)     计价
                                              │               └─baidu_std──▶ promotion(C++ bRPC)  促销
                                              │
                                              └─ 同一事务写 orders + outbox ──▶ outbox-relay ──▶ RabbitMQ
                                                                                    │
         ┌───────────────────────────────────────────────────────────────────────────┤
         ▼                              ▼                                 ▼
 inventory(Go) 确认/释放预占      notification(Python) 通知 + 读模型      payment-adapter(C) 发起支付
                                                                          └─ 支付回调验签 → outbox → payment.succeeded
```

一次下单即可覆盖：同步调用（查询价格、预占库存）、跨服务写入、最终一致性（outbox/inbox）、补偿（超时释放预占）、降级（促销失败按原价）、限流（网关）、熔断（网格）。

## 2. 服务拆分

| 服务 | 语言 / 主要框架 | 职责 | 选型理由 |
|---|---|---|---|
| `order` | Go 1.27 / grpc-go、pgx v5、amqp091-go | 下单、订单状态机、Outbox 写入与投递（relay）、消费支付结果 | 并发与事务密集，Go 的 goroutine + context 超时模型最合适 |
| `inventory` | Go 1.27 / grpc-go、pgx v5 | 库存查询、预占（带过期）、确认、释放；消费 `order.*` 事件 | 高并发扣减（需求方明确“并发相关用 Go”）；用 `SELECT … FOR UPDATE` + 存储过程保证不超卖 |
| `pricing` | C++26 / Apache bRPC 1.18 | 计价：原价 × 数量 + 调用 promotion 计算优惠；对 Go 暴露 gRPC（bRPC 原生支持 h2/gRPC 协议） | 计算密集；演示 bRPC 多协议同端口 |
| `promotion` | C++26 / bRPC（baidu_std） | 促销规则（满减、折扣），只被 pricing 用 baidu_std 协议调用 | 演示 C++ 服务之间走 bRPC 原生协议 |
| `recommendation` | C++26 / bRPC | 基于 pgvector 的“相似商品”召回（向量检索），bRPC 内置 /vars 观测 | 演示向量检索 + C++（第 3 阶段） |
| `risk` | C++26 / bRPC | 下单风控评分（频率、金额、距离异常） | 低延迟规则计算（第 3 阶段） |
| `payment-adapter` | C23 / libmicrohttpd、OpenSSL HMAC | 模拟支付渠道回调、HMAC 验签、写自己的收单表 + outbox | 职责小、偏协议与字节处理，适合 C（第 3 阶段） |
| `notification` | Python 3.15 / aio-pika、psycopg 3 | 消费订单/支付事件，发送通知（模拟），维护读模型投影 | 异步 IO 消费者，Python 生态成熟（第 3 阶段） |
| `bff` | Node.js 26 LTS + TypeScript 7 / GraphQL Yoga、@grpc/grpc-js | 对前端提供 GraphQL，聚合 order/inventory/recommendation | 前端同语言栈，GraphQL 生态最完整（第 4 阶段） |
| `web` | React 19 + Vite 8 + TypeScript 7 + Apollo Client 4 | 商品列表、下单、订单状态实时查看 | 需求方指定 React + GraphQL（第 4 阶段） |

> 为什么 BFF 选 GraphQL Yoga：它是 The Guild 维护的符合 GraphQL over HTTP 规范的服务端，基于 Fetch API，原生支持订阅（SSE）、Envelop 插件（含 OpenTelemetry / Prometheus 插件），比 Apollo Server 更轻量。文档：https://the-guild.dev/graphql/yoga-server/docs

## 3. 通信矩阵

| 调用方 → 被调方 | 协议 | 同步/异步 | 说明 |
|---|---|---|---|
| web → APISIX → bff | HTTP/1.1 + GraphQL | 同步 | APISIX 做限流、鉴权、超时 |
| bff → order / inventory / recommendation | gRPC | 同步 | 超时 + deadline 透传 |
| order → inventory | gRPC | 同步 | `Reserve` 预占，必须立即知道结果 |
| order → pricing | gRPC（bRPC 服务端的 h2:grpc 协议） | 同步 | 证明 Go gRPC 客户端可直接调用 bRPC 服务 |
| pricing → promotion | bRPC baidu_std | 同步 | C++ 之间走 bRPC 原生协议；失败则降级为“无优惠” |
| order → RabbitMQ（经 outbox） | AMQP 0-9-1 | 异步 | `order.created` / `order.cancelled` / `order.paid` |
| payment-adapter → RabbitMQ（经 outbox） | AMQP | 异步 | `payment.succeeded` / `payment.failed` |
| inventory / notification / order 消费 | AMQP | 异步 | 每个消费者独立队列 + 死信队列，Inbox 幂等 |

原则：**下单当下必须拿到结果的（价格、库存）走同步；状态传播与副作用走 MQ**。

接口契约集中放在 `proto/`，各语言从同一份 `.proto` 生成代码。

## 4. 数据库设计（PostgreSQL 19）

每个服务一个 schema、一个登录角色（最小权限），同一个实例便于本地演示；生产可拆实例。

| 特性 | 用在哪里 |
|---|---|
| **UUIDv7 主键** | 所有表 `id uuid PRIMARY KEY DEFAULT uuidv7()`（PG18+ 内置，时间有序、索引友好）。文档：https://www.postgresql.org/docs/current/functions-uuid.html |
| **外键** | `order_items → orders / catalog.products`、`stock_reservations → stock`、`orders → customers` 等，`ON DELETE` 策略明确 |
| **触发器** | `updated_at` 自动维护；订单状态机合法性校验（非法流转直接报错）；状态变更写审计历史 |
| **联合索引** | `(customer_id, created_at DESC)` 查询我的订单；`(status, available_at)` 部分索引供 outbox 抢占；`(sku_id, warehouse_id)` 唯一 |
| **存储过程 / 函数** | `order_svc.place_order(...)` 一个事务内写订单、明细、outbox；`inventory_svc.reserve_stock(...)`、`release_expired_reservations()` |
| **向量（pgvector）** | `catalog.products.embedding vector(8)` + HNSW 索引，`catalog.similar_products()` |
| **坐标与距离（PostGIS）** | 仓库/收货地址 `geography(Point,4326)`，`inventory_svc.nearest_warehouses()` 用 `<->` KNN + `ST_Distance` |
| **视图 / 物化视图** | `ops.v_outbox_status`、`ops.v_inbox_status`（任务状态）；`order_svc.v_order_summary`；`report.mv_daily_sales` 物化视图 |
| **分区** | `order_svc.order_status_history` 按月 RANGE 分区；`ops.outbox_published_archive` 按月分区归档 |
| **权限控制** | 角色：`app_owner`(迁移) / `order_svc` / `inventory_svc` / `pricing_svc` / `notification_svc` / `bff_reader` / `analyst_ro`；`GRANT` 到列/函数粒度；`orders` 开启 **RLS**，`bff_reader` 只能看到 `app.customer_id` 对应的订单 |

### 4.1 本地消息表（Outbox）与最终一致性
1. 业务写入与 `order_svc.outbox` 插入在**同一事务**（由存储过程 `place_order` 保证）。
2. relay 用 `FOR UPDATE SKIP LOCKED` 批量抢占 `status='pending' AND available_at<=now()` 的行，开启 RabbitMQ **publisher confirms**，收到 ack 后才标记 `published`；失败则 `attempt_count+1` 并指数退避写回 `available_at`，超阈值标记 `dead`。
3. 消费者使用 `inbox` 表：`event_id` 主键，`INSERT … ON CONFLICT DO NOTHING` 与业务更新同事务 → 重复投递不重复生效。
4. 消费失败 `nack(requeue=false)` 进死信队列（DLX），可人工重放。
5. 预占库存带 `expires_at`，后台任务定时释放过期预占，并发出补偿事件。
6. 后续可用 Debezium CDC 替代轮询（第 8 阶段，与 Kafka 一起）。

## 5. 治理：熔断 / 降级 / 限流 / 超时 / 重试分层

| 能力 | APISIX 网关 | Istio 网格 | 应用内 |
|---|---|---|---|
| 限流 | **主**：`limit-req` / `limit-count` 按 IP/路由/消费者 | 可选 local rate limit | 业务配额（每用户每分钟下单数，存储过程校验） |
| 熔断 | `api-breaker` 入口保护 | **主**：DestinationRule `outlierDetection` + `connectionPool` | 重试判定：非幂等写不重试 |
| 超时 | 路由 `timeout` | Gateway API HTTPRoute `timeouts`（GAMMA） | gRPC deadline / `context.WithTimeout` / bRPC `timeout_ms` |
| 重试 | 不重试写请求 | HTTPRoute `retry`（只重试未被处理的请求） | outbox relay 指数退避 |
| 降级 | `fault-injection` 演练 | 摘除异常实例 | **主**：促销失败→按原价；推荐失败→空列表；库存超时→“繁忙请重试” |

## 6. 可观测性与可用性

| 维度 | 方案 |
|---|---|
| 指标 | Go：`prometheus/client_golang` `/metrics`；C++：bRPC 内置 `/brpc_metrics`（Prometheus 格式）；Python：`prometheus-client`；RabbitMQ：内置 prometheus 插件 `:15692`；PG：`postgres_exporter`。Prometheus 抓取，Grafana 看板 |
| 链路追踪 | OpenTelemetry SDK（Go/Python/Node），OTLP → OpenTelemetry Collector → Tempo；`traceparent` 随 outbox 行落库、写入 AMQP 消息头，跨 MQ 串联；C payment-adapter 透传 traceparent 并写入日志；C++ bRPC 服务用 opentelemetry-cpp（`platform/cpp/simple_otel`，OTLP/HTTP）产生 SERVER / CLIENT span |
| 日志 | 结构化 JSON 输出 stdout（Go slog / Python / Node / C 均为 JSON），带 `trace_id`、`span_id`；Docker json-file（带 compose 服务名标签）→ OTel Collector `file_log` 接收器解析 → Loki 原生 OTLP；Grafana Tempo↔Loki 双向跳转。（Promtail 已停止维护，故未采用） |
| 健康检查 | 每个服务 `/healthz`（存活）与 `/readyz`（就绪：依赖 DB/MQ 可用）；gRPC Health Checking Protocol；compose `healthcheck` / K8S probes |
| 优雅停机 | 捕获 SIGTERM → 停止接新请求 → 等待在途请求/消费完成 → 关闭连接池 |
| 任务状态 | `ops.v_outbox_status`、`ops.v_inbox_status`、`ops.jobs`；order 服务 `/debug/outbox`；RabbitMQ 管理界面 `:15672` |
| 线程转储 | Go：`/debug/pprof/goroutine?debug=2`；C++：bRPC 内置 `/threads`、`/bthreads`、`/hotspots`，以及 `scripts/threaddump.sh` 用 gdb/eu-stack 附加；C：同 gdb/eu-stack；Python：`py-spy dump` |
| 压测 | k6（容器运行），脚本在 `e2e/loadtest/`，阈值写在脚本内；结果推送到 Prometheus remote write |

## 7. 部署

- **开发（第 1–4 阶段）**：`deploy/compose/compose.yaml`，`docker compose up -d` 一键起全部；可选 profile `obs`（Prometheus/Grafana/Tempo/Loki/Collector）、`load`（k6）。
- **集群（第 5–6 阶段）**：kind（节点是容器，kube-proxy nftables 模式）→ 安装 Gateway API CRD（standard v1.7.0）→ istioctl 安装 Istio（minimal + 原生 nftables；Istio 同时是 Gateway API 的实现）、Helm 安装 Prometheus（prometheus-community/prometheus）；自研服务、数据层集群（CloudNativePG 3 实例、RabbitMQ Cluster Operator 3 节点、Redis Cluster 3 主 3 从、Strimzi Kafka 3 节点）、Istio 策略 + Gateway API 路由与 APISIX（standalone，无 etcd；仅 K8S 有网关，compose 没有）用 Kustomize（`deploy/k8s/base` + `mesh` + `gateway` → `overlays/kind`），一键脚本 `scripts/k8s-up.sh`。

## 8. 目录结构

```
simple/
├── docs/            PLAN.md、VERSIONS.md、架构与运维文档、runbooks/
├── proto/           所有 .proto 契约（gRPC / bRPC 共用）
├── contracts/gen/go/          由 proto 生成的 Go 代码（scripts/gen-proto.sh）
├── platform/go/ Go 服务共用：日志、DB、AMQP、Kafka、Redis、追踪、运维 HTTP、优雅停机
├── platform/cpp/        C++ bRPC 服务共用的 OpenTelemetry 封装（cmake/ 下是共用的 CMake 片段）
├── db/migrations/   按序号执行的 SQL 迁移（含全部数据库特性）；e2e/seed/sql/ 数据集校验与补货 SQL；db/tests/ 特性自检
├── docker/          公共基础镜像（brpc-base、brpc-otel-base、postgres、patroni）
├── services/
│   ├── order/            Go
│   ├── inventory/        Go
│   ├── pricing/          C++ bRPC
│   ├── promotion/        C++ bRPC
│   ├── recommendation/   C++ bRPC（pgvector 相似商品）
│   ├── risk/             C++ bRPC（规则风控）
│   ├── payment-adapter/  C23（支付回调验签 + outbox relay）
│   ├── notification/     Python（通知，inbox 幂等）
│   ├── bff/              Node.js + TS GraphQL（graphql-yoga）
│   └── web/              React + Vite + Apollo Client（nginx 托管）
├── deploy/
│   ├── compose/     docker compose 及 Prometheus/Grafana/OTel Collector/Tempo/Loki 配置
│   └── k8s/         kind、Istio、Prometheus Helm values、Kustomize（base/mesh/gateway/overlays）
├── e2e/loadtest/        k6 脚本（lib/hot.js 按真实数据集热度抽样）
├── tools/           数据集生成器（seed/）、告警 webhook 接收端（alert-sink/）
└── scripts/         部署、冒烟、演练、备份、对账、线程转储等脚本；ci/ 下是 CI 共用的检查
```

## 9. 里程碑

| 阶段 | 内容 | 完成标准 |
|---|---|---|
| M1 | 仓库骨架、PLAN/README/VERSIONS、数据库迁移（全部 DB 特性）、compose（PG + RabbitMQ） | `docker compose up` 后迁移成功，特性自检 SQL 全部通过 |
| M2 | order(Go) + inventory(Go) + pricing/promotion(C++ bRPC) 打通下单；outbox → RabbitMQ → inventory 确认预占 | 冒烟脚本：下单成功、事件被消费、inbox 去重生效 |
| M3 | payment-adapter(C)、notification(Python)、recommendation/risk(C++) | 下单 → 支付回调 → 通知全流程 |
| M4 | bff(Node/TS GraphQL) + web(React) | 浏览器下单并看到状态变化 |
| M5 | 可观测性全量：Prometheus/Grafana/Tempo/Loki/Collector，看板 + 告警 | 能看到 outbox 积压、一条跨 MQ 的完整 trace |
| M6 | kind + Istio + APISIX 部署，治理策略生效 | 压测时限流生效；pricing 故障注入时熔断 + 降级 |
| M7 | 故障演练手册：限流、熔断、降级、补偿、线程转储 | README 中步骤可重复执行 |
| M8 | 引入 Kafka（+ Debezium CDC 可选） | 事件双写或迁移方案文档 + 演示 |

进度（2026-11-26）：M1–M7 ✅；M8 ✅（compose）——同一 outbox 两个投递游标（RabbitMQ 主链路 + Kafka 分析旁路），
analytics 消费者，取舍与演练见 [docs/kafka.md](kafka.md)；运维手册见 [docs/runbooks/](runbooks/README.md)。

## 10. 后续可完善
已完成（原列表中的项）：K8S 部署 Kafka（Strimzi）与 analytics、Kafka broker 指标；中间件改用 Operator（CloudNativePG、
RabbitMQ Cluster Operator）；outbox/inbox 保留策略（platform/db/migrations/0026.3_retention.sql）。

仍未做：
- Debezium CDC（整库变更）；Schema Registry
- outbox/inbox 对账 API 与自动重放工具（目前是 e2e/reconcile.sh + scripts/dlq.sh）
- 多租户（`tenant_id` + RLS）
- APISIX JWT 鉴权、金丝雀发布；Istio 流量镜像
- KEDA 按队列长度 / Kafka 消费延迟扩缩容消费者
- 契约测试（buf breaking）、kind 上跑 CI
- 各语言统一轻量 SDK（超时、重试、inbox、metrics、trace）
