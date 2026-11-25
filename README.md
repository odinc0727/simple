# simple —— 多语言电商订单微服务示例

Go · C++26（Apache bRPC）· C23 · Python · Node.js/TypeScript（GraphQL BFF）· React
PostgreSQL 19（UUIDv7 / PostGIS / pgvector / 分区 / RLS）· RabbitMQ（Transactional Outbox + Inbox）
Docker Compose（开发）· kind + Istio + APISIX（集群）· Prometheus / Grafana / OpenTelemetry / Loki

- 总体设计与路线图：[docs/PLAN.md](docs/PLAN.md)
- 版本清单与来源：[docs/VERSIONS.md](docs/VERSIONS.md)
- 当前进度：见 PLAN.md §9 里程碑；本 README 只记录**已实现且已验证**的内容

## 宿主机要求

只需要一个容器运行时（Docker Engine / Docker Desktop / OrbStack / Colima 任一，提供 `docker compose` v2+）。
**不需要**在宿主机安装 Go、GCC、Python、Node、PostgreSQL、RabbitMQ；所有构建与运行都在容器中完成。
所有端口只绑定 `127.0.0.1`。

## 快速开始

```bash
# 1) 构建 bRPC 基础镜像（首次约 3–5 分钟）
docker build -t simple/brpc-base:1.18.0 docker/brpc-base

# 2) 启动全部服务（含数据库迁移）
docker compose -f deploy/compose/compose.yaml up -d --build
docker compose -f deploy/compose/compose.yaml ps

# 3) 数据库特性自检（uuidv7 / 向量 / 距离 / 触发器 / 外键 / RLS / 列权限 / 物化视图 / 分区）
scripts/db-check.sh

# 4) 端到端冒烟测试（下单 → 计价 → 预占 → outbox → RabbitMQ → 消费确认 → 幂等）
scripts/smoke.sh

# 5) 可观测性（Prometheus :9090，Grafana :3000 admin/admin，看板“simple 总览”）
docker compose -f deploy/compose/compose.yaml --profile obs up -d

# 6) 压测（k6 容器）
docker compose -f deploy/compose/compose.yaml --profile load run --rm k6 run -e RATE=100 -e DURATION=30s /scripts/order.js
```

## 服务与端口（当前已实现）

| 服务 | 语言 | 端口（宿主机→容器） | 说明 |
|---|---|---|---|
| order | Go 1.27 | 8081→8080 HTTP，9091→9090 gRPC | 下单、outbox relay |
| inventory | Go 1.27 | 8082→8080 HTTP，9092→9090 gRPC | 预占库存、消费订单事件 |
| pricing | C++26 / bRPC | 8001 | 计价；同端口支持 gRPC / baidu_std / HTTP+JSON |
| promotion | C++26 / bRPC | 8002 | 促销规则（被 pricing 以 baidu_std 调用） |
| notification | Python 3.15 | 8083→8080 | 消费 order.created，记录通知（inbox 幂等） |
| postgres | PostgreSQL 19 | 5432 | `postgres/postgres`（各服务角色密码=角色名，仅开发） |
| rabbitmq | RabbitMQ 4.4 | 5672、15672（管理界面）、15692（指标） | `simple/simple` |

## 常用操作

```bash
# 下单
curl -s -X POST localhost:8081/v1/orders -H 'Idempotency-Key: demo-1' -d '{
  "customer_id":"019abb00-0000-7000-8000-000000000001",
  "items":[{"product_id":"019abb00-0000-7000-8000-000000000101","quantity":2}],
  "ship_to":{"lon":120.1551,"lat":30.2741}}'

# 直接调 C++ 计价服务（bRPC 自动把 HTTP+JSON 映射为 protobuf）
curl -s localhost:8001/simple.pricing.v1.PricingService/Quote \
  -d '{"customer_id":"x","items":[{"product_id":"p","quantity":2,"unit_price_cents":39900}]}'
```

### 可观测性 / 任务状态

| 目的 | 地址 |
|---|---|
| 存活 / 就绪 | `localhost:8081/healthz`、`localhost:8081/readyz`（inventory 为 8082）；bRPC：`localhost:8001/health` |
| Prometheus 指标 | Go：`/metrics`；bRPC：`/brpc_metrics`；RabbitMQ：`localhost:15692/metrics` |
| Outbox 积压与后台任务 | `localhost:8081/debug/outbox`；SQL：`ops.v_outbox_status`、`ops.v_inbox_status`、`ops.v_job_latest` |
| 队列状态 | http://localhost:15672 （队列 `inventory.order-events`、死信 `*.dlq`、未路由 `simple.events.unrouted`） |
| bRPC 内置面板 | `localhost:8001/status`、`/vars`、`/connections`、`/flags` |

### 线程转储

```bash
scripts/threaddump.sh order       # Go goroutine 全量栈（pprof debug=2）
scripts/threaddump.sh pricing     # eu-stack 原生线程栈 + bRPC /bthreads
scripts/threaddump.sh notification  # py-spy dump
```
输出在 `diagnostics/out/`。

### 降级 / 熔断演练（应用层）

```bash
# promotion 100% 失败 → pricing 降级为无优惠（promotion_degraded），下单不受影响
curl 'localhost:8002/flags/fail_ratio?setvalue=1'
# 恢复
curl 'localhost:8002/flags/fail_ratio?setvalue=0'
# 停掉 pricing → order 降级为原价（pricing_degraded=true），order_degraded_total 指标增加
docker compose -f deploy/compose/compose.yaml stop pricing
```

## 当前进度（2026-11-26）

| 里程碑 | 状态 |
|---|---|
| M1 骨架 / 文档 / 数据库迁移 / compose(PG+RabbitMQ) | ✅ 已完成并验证（`scripts/db-check.sh`） |
| M2 order + inventory(Go) + pricing/promotion(C++ bRPC) + outbox→RabbitMQ | ✅ 已完成并验证（`scripts/smoke.sh`、k6 500 单/秒 20s 无错误） |
| M3 notification(Python) | ✅ 已完成并验证；payment-adapter(C)、recommendation/risk(C++) ⏳ 未开始 |
| M4 BFF(Node/TS GraphQL) + web(React) | ⏳ 未开始 |
| M5 可观测性 | 🔶 Prometheus + Grafana + 告警规则 + postgres_exporter 已完成；OpenTelemetry 链路追踪、Loki 日志 ⏳ 未开始 |
| M6 kind + Istio + APISIX | ⏳ 未开始 |
| M7 故障演练手册 | 🔶 README 中已有应用层降级演练 |
| M8 Kafka | ⏳ 未开始 |

## 目录

见 [docs/PLAN.md §8](docs/PLAN.md#8-目录结构)。

## 提交规范

[Conventional Commits 1.0.0](https://www.conventionalcommits.org/zh-hans/v1.0.0/)：`feat` / `fix` / `docs` / `build` / `refactor` / `test` / `chore` / `style`，scope 为服务或模块名。
