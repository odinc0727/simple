# simple —— 多语言电商订单微服务示例

Go · C++26（Apache bRPC）· C23 · Python · Node.js/TypeScript（GraphQL BFF）· React
PostgreSQL 19（UUIDv7 / PostGIS / pgvector / 分区 / RLS）· RabbitMQ（Transactional Outbox + Inbox，主链路）· Kafka 4.4 KRaft（分析旁路）
Docker Compose（开发，无网关）· kind + Istio + Gateway API + APISIX（集群）· Prometheus / Grafana / OpenTelemetry / Loki

- **架构（目录、服务清单、数据归属、服务间协作、迁移、CI）：[docs/architecture.md](docs/architecture.md)**；每个服务的接口 / 依赖 / 开发命令见 `services/<name>/README.md`
- 总体设计与路线图：[docs/PLAN.md](docs/PLAN.md)
- 版本清单与来源：[docs/VERSIONS.md](docs/VERSIONS.md)
- 运维手册：[docs/runbooks/](docs/runbooks/README.md)（线程转储、outbox / DLQ、补偿、压测、告警处置与演练、备份恢复）
- Kubernetes 部署（kind + Istio + Gateway API 入口与网格路由 + APISIX + Strimzi + Prometheus/Alertmanager）：[deploy/k8s/README.md](deploy/k8s/README.md)
- 中间件完善度清单（指标 / 健康检查 / 资源限制 / PDB / 持久化 / 看板 / 告警 / 备份）：[docs/middleware.md](docs/middleware.md)
- 数据库慢查询 / 索引排查（真实规模数据集定义、pg_stat_statements、auto_explain、前后对比）：[docs/db-performance.md](docs/db-performance.md)
- 服务间契约（gRPC / bRPC 接口、异步事件 JSON Schema、代码生成、兼容性检查）：[contracts/README.md](contracts/README.md)
- Kafka 设计与取舍：[docs/kafka.md](docs/kafka.md)
- 密钥治理（本地生成、K8S Secret、生产 External Secrets / Vault）：[docs/secrets.md](docs/secrets.md)
- 当前进度：见 PLAN.md §9 里程碑；本 README 只记录**已实现且已验证**的内容

## 宿主机要求

只需要一个容器运行时（Docker Engine / Docker Desktop / OrbStack / Colima 任一，提供 `docker compose` v2+）。
**不需要**在宿主机安装 Go、GCC、Python、Node、PostgreSQL、RabbitMQ；所有构建与运行都在容器中完成。
所有端口只绑定 `127.0.0.1`。

## 快速开始

```bash
# 1) 构建 bRPC 基础镜像（首次约 3–5 分钟）+ 叠加 opentelemetry-cpp 1.30.0（C++ 服务 server span）
docker build -t simple/brpc-base:1.18.0 platform/cpp/images/brpc-base
docker build -t simple/brpc-otel-base:1.18.0-otel1.30.0 platform/cpp/images/brpc-otel-base

# 2) 启动全部服务（含数据库迁移）+ 可观测性。脚本先运行 scripts/gen-secrets.py 生成本地密钥
#    （deploy/compose/.env，不提交；仓库中没有任何明文密码，见 docs/secrets.md），再 docker compose up -d --build --wait
scripts/compose-up.sh --profile obs          # 不要可观测性时去掉 --profile obs（此时各服务 OTel SDK 关闭）
docker compose -f deploy/compose/compose.yaml ps

# 3) 数据库特性自检（uuidv7 / 向量 / 距离 / 触发器 / 外键 / 服务边界 / 列权限 / 任务状态视图 / 分区）
scripts/db-check.sh

# 4) 端到端冒烟测试（下单 → 计价 → 预占 → outbox → RabbitMQ → 消费确认 → 幂等
#    → 支付回调(C) → paid/cancelled → 通知；风控拒单；相似商品推荐）
e2e/smoke.sh
e2e/smoke-graphql.sh                       # 经 BFF 的 GraphQL 冒烟（客户隔离、风控、taskStatus）
WEB_URL=http://localhost:8088 npm --prefix services/web ci && npm --prefix services/web run e2e   # 浏览器 e2e（需本机 Chrome）

# 5) 可观测性（Prometheus :9090，Grafana :3000 匿名只读 / admin 密码见 .env 的 GRAFANA_ADMIN_PASSWORD，
#    看板“simple 总览”；OTel Collector :4317/:4318 → Tempo :3200（链路）/ Loki :3100（日志，按 trace_id 关联））
#    第 2 步没带 obs 时，之后再运行 scripts/compose-up.sh --profile obs 即可：OTEL_SDK_DISABLED 由 true 变 false，
#    Compose 重建业务服务，且按 depends_on 先起 Collector（原因见 compose.yaml 头部“启动顺序”）
e2e/verify-tracing.sh   # 一次下单+支付，断言 10 个服务（含 C/C++、analytics）都在同一 trace 中有 span

# 6) 压测（k6 容器）
docker compose -f deploy/compose/compose.yaml --profile load run --rm k6 run -e RATE=100 -e DURATION=30s /scripts/order.js

# 6b) 真实规模数据集（可选，默认 medium：2 万 SKU / 20 万客户 / 60 万历史订单，固定种子可复现；生成文件不入库）
#     生成 + COPY 加载 + 一致性校验 + VACUUM ANALYZE + 导出 k6 热度样本，medium 首次约 3 分钟；只能加载到全新数据库
e2e/seed/seed-load.sh                       # --scale small|medium|large  --end 2026-11-26T11:00:00Z（同一 --end 数据相同）
e2e/seed/seed-restock.sh                    # 多轮高压测试前补热卖品库存并重新导出 e2e/loadtest/data/hot.json
#     K8S（CNPG）：同样两条命令加 --target k8s，再把 hot.json 建成 ConfigMap k6-hot，见 docs/runbooks/load-testing.md

# 7) Kubernetes（kind + Istio + APISIX + Prometheus），详见 deploy/k8s/README.md
scripts/k8s-up.sh        # 前端 localhost:18080，GraphQL localhost:18080/graphql，Prometheus localhost:19090
```

浏览器访问前端：http://localhost:8088 （nginx 托管 React，`/graphql` 反代到 BFF）。

## 服务与端口（compose）

| 服务 | 语言 | 端口（宿主机→容器） | 说明 |
|---|---|---|---|
| order | Go 1.27 | 8081→8080 HTTP，9091→9090 gRPC | 下单、outbox relay |
| inventory | Go 1.27 | 8082→8080 HTTP，9092→9090 gRPC | 预占库存、消费订单事件 |
| pricing | C++26 / bRPC | 8001 | 计价；同端口支持 gRPC / baidu_std / HTTP+JSON |
| promotion | C++26 / bRPC | 8002 | 促销规则（被 pricing 以 baidu_std 调用） |
| notification | Python 3.15 | 8083→8080 | 消费 order.created / order.paid / order.cancelled，记录通知（inbox 幂等） |
| risk | C++26 / bRPC | 8003 | 规则风控（大额/高频拒单），order 下单前同步调用 |
| recommendation | C++26 / bRPC | 8004 | 相似商品（pgvector HNSW 余弦距离） |
| payment-adapter | C23 | 8085→8080 | 支付回调 `POST /v1/payments/callback`（HMAC 验签、幂等）+ outbox relay → RabbitMQ |
| analytics | Go 1.27 | 8086→8080 | Kafka 消费组：订单事件按天聚合（`analytics_svc`），event_id 去重 |
| kafka-1/2/3 | Kafka 4.4.0（KRaft，3 broker，RF=3 / min.insync=2） | 29092 / 29093 / 29094（box 调试） | 主题 `simple.order-events`（6 分区，key=订单 id）；order 的 Kafka relay 从 outbox 投递 |
| bff | Node.js 26 / TypeScript 7 | 4000 | GraphQL（graphql-yoga），`x-customer-id` 身份；订单 / 时间线经 order gRPC、可售量经 inventory gRPC（失败降级为 0），推荐失败降级为空列表 |
| web | React 19 / Vite 8（nginx） | 8088→8080 | 下单、订单时间线、任务状态（outbox/inbox） |
| otel-collector / tempo / loki / grafana | — | 4317·4318 / 3200 / 3100 / 3000 | `obs` profile：链路、日志、看板 |
| postgres（经 HAProxy） | PostgreSQL 19 ×3（Patroni 4.1.5 + etcd v3.7.4） | 5432 主库、5433 只读副本 | 超级用户 `postgres`，密码 `POSTGRES_PASSWORD`；各服务角色密码 `DB_PASSWORD_<ROLE>`（均在 `deploy/compose/.env`）。应用连别名 `postgres:5432`，由 HAProxy 探活打到当前主库 |
| rabbitmq（经 HAProxy） | RabbitMQ 4.4.1 ×3（quorum 队列） | 5672、15672（管理界面） | 用户 `simple`，密码 `RABBITMQ_PASSWORD`（`deploy/compose/.env`）。节点指标仍在各容器 :15692 |
| redis-0..5 | Redis 8.12.0 Cluster（3 主 3 从） | 不映射到宿主机 | 密码 `REDIS_PASSWORD`。order 幂等键缓存、bff 商品缓存；不可用时回落数据库（[docs/middleware.md](docs/middleware.md)） |
| haproxy | HAProxy 3.4.8 | 8404（`/stats`、`/metrics`） | 也映射 5432 / 5433 / 5672 / 15672（见上） |
| prometheus | Prometheus 3.16 | 9090 | 告警规则 `deploy/compose/prometheus/alerts.yml`（与 K8S 同源，`scripts/ci/check-alerts.sh` 校验） |
| alertmanager | Alertmanager 0.35.1 | 9093 | 分组 / 抑制 / 恢复通知 → alert-sink |
| alert-sink | Python 3.15（标准库） | 9096→8080 | 本地 webhook 接收器：`curl localhost:9096/alerts` 查看收到的告警通知（[deploy/alert-sink](deploy/alert-sink/alert_sink.py)） |
| postgres-exporter / kafka-exporter | — | 9187 / 9308（仅容器网络） | PG（最小权限角色 `postgres_exporter`，`pg_monitor`）与 Kafka 消费组 lag 指标 |

## 架构（compose 数据层集群）

```mermaid
flowchart LR
  subgraph apps [应用]
    order
    bff
    others[其它服务]
  end
  haproxy["HAProxy<br/>postgres / rabbitmq 别名"]
  subgraph pg [PostgreSQL Patroni]
    pg0[pg-0]
    pg1[pg-1]
    pg2[pg-2]
  end
  etcd[etcd-0/1/2]
  subgraph rmq [RabbitMQ]
    r0[rabbitmq-0]
    r1[rabbitmq-1]
    r2[rabbitmq-2]
  end
  subgraph rds [Redis Cluster]
    redis
  end
  subgraph kf [Kafka KRaft]
    k1[kafka-1]
    k2[kafka-2]
    k3[kafka-3]
  end
  order --> haproxy
  bff --> haproxy
  others --> haproxy
  haproxy -->|"5432 /primary"| pg
  haproxy -->|"5433 /replica"| pg
  haproxy -->|5672 leastconn| rmq
  pg --- etcd
  order -->|REDIS_ADDRS 多种子| rds
  bff -->|REDIS_ADDRS 多种子| rds
  order -->|KAFKA_BROKERS| kf
```

K8S 对应关系：CloudNativePG Service `postgres-rw` / `postgres-ro`，RabbitMQ Cluster Operator Service `rabbitmq`，Redis StatefulSet `redis-0..5.redis-headless`，Strimzi bootstrap `simple-kafka-kafka-bootstrap`。方案与理由、资源配额见 [docs/middleware.md](docs/middleware.md)；故障演练数字见 [docs/runbooks/ha-failover.md](docs/runbooks/ha-failover.md)。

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
| 链路追踪 | Grafana → Explore → Tempo（服务 bff / order / inventory / notification）；traceparent 经 outbox 行与 AMQP 头跨 MQ 传递 |
| 日志 | Grafana → Explore → Loki：`{service_namespace="simple"} \| trace_id="<id>"`；Tempo 中 span 可一键跳转到日志 |
| GraphQL 任务状态 | `query { taskStatus { outbox { source status messages } } }` |
| Prometheus 指标 | Go：`/metrics`；bRPC：`/brpc_metrics`；RabbitMQ：`localhost:15692/metrics` |
| Outbox 积压与后台任务 | `localhost:8081/debug/outbox`；SQL：`ops.v_outbox_status`、`ops.v_inbox_status`、`ops.v_job_latest` |
| 队列状态 | http://localhost:15672 （队列 `inventory.order-events`、死信 `*.dlq`、未路由 `simple.events.unrouted`） |
| bRPC 内置面板 | `localhost:8001/status`、`/vars`、`/connections`、`/flags` |

### 线程转储

```bash
scripts/threaddump.sh order       # Go goroutine 全量栈（pprof debug=2）
scripts/threaddump.sh pricing     # eu-stack 原生线程栈 + bRPC /bthreads
scripts/threaddump.sh notification  # py-spy dump
scripts/threaddump.sh risk          # 同 pricing（recommendation 亦同）
scripts/threaddump.sh payment-adapter  # C：eu-stack 原生线程栈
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
# 停掉 recommendation → BFF 的 similar 返回 []，bff_degraded_total 增加
docker compose -f deploy/compose/compose.yaml stop recommendation
```

网关限流 / 网关熔断（APISIX，仅 K8S）与网格异常检测 / 重试 / 超时（Gateway API HTTPRoute + Istio）演练见 [deploy/k8s/README.md](deploy/k8s/README.md)。

## CI 与单元测试

每个服务有自己的 CI 入口 `services/<name>/ci.sh [lint|test|it|build]`（只依赖 docker）和路径过滤的工作流
`.github/workflows/svc-<name>.yml`：只有该服务目录或它依赖的 `contracts/`、`platform/`、迁移变化时才运行。
契约与平台层各有 [`contracts.yml`](.github/workflows/contracts.yml)、[`platform.yml`](.github/workflows/platform.yml)。
整仓门禁 [`.github/workflows/ci.yml`](.github/workflows/ci.yml)（push 到 main / PR / 手动）三个 job 只调用 `scripts/ci/*.sh`，本地与 CI 一致：

| Job | 脚本 | 内容 |
|---|---|---|
| lint | `scripts/ci/lint.sh`、`scripts/ci/check-alerts.sh` | 契约（buf lint / breaking、生成代码、事件 schema）；各服务 `ci.sh lint`（gofmt + go vet、ruff、C/C++ 编译告警、tsc）；shellcheck；actionlint；kustomize 渲染全部 K8S 入口；Markdown 链接 / 锚点；promtool 规则检查与单测（平台 + 服务自有告警）、amtool、compose / K8S 告警同步、runbook 锚点 |
| unit | `scripts/ci/unit.sh` | 各服务 `ci.sh test`；有数据库的服务 `ci.sh it`（临时 PostgreSQL 跑完全部迁移，以本服务角色执行）；平台 Go 库、维护进程；迁移测试 `platform/db/test-migrations.sh`；脚本与数据集生成器测试 |
| compose-smoke | `scripts/ci/compose-smoke.sh --fresh --down` | 构建基础镜像 → `compose-up.sh --profile obs`（随机生成本次密钥）→ REST / GraphQL 冒烟、db-check、事件负载按 schema 校验、链路；失败时打印容器状态与日志 |

代码格式（C/C++ clang-format、Python ruff format 8 空格，Go gofmt）：`scripts/format.sh [--check]`，规则与原因见 [docs/formatting.md](docs/formatting.md)。

本地验证：直接运行上述脚本；或用 [act](https://nektosact.com/) 跑 lint / unit
（`act -j lint --bind -P ubuntu-24.04=catthehacker/ubuntu:act-24.04`，`--bind` 让容器内 `docker run -v $PWD` 的路径与宿主一致）。
外部链接（需要外网）：`python3 scripts/check-links.py`（检查全部受版本控制文件中的 URL，跳过本地地址与需登录的站点）。
compose-smoke 依赖宿主机端口（localhost:8080 等），在 act 的 job 容器里无法访问，请直接运行脚本。

## 当前进度（2026-11-29）

| 里程碑 | 状态 |
|---|---|
| M1 骨架 / 文档 / 数据库迁移 / compose(PG+RabbitMQ) | ✅ 已完成并验证（`scripts/db-check.sh`） |
| M2 order + inventory(Go) + pricing/promotion(C++ bRPC) + outbox→RabbitMQ | ✅ 已完成并验证（`e2e/smoke.sh`、k6 500 单/秒 20s 无错误） |
| M3 notification(Python)、payment-adapter(C)、risk/recommendation(C++) | ✅ 已完成并验证（`e2e/smoke.sh` 步骤 1–10） |
| M4 BFF(Node/TS GraphQL) + web(React) | ✅ 已完成并验证（`e2e/smoke-graphql.sh`、浏览器 e2e） |
| M5 可观测性 | ✅ Prometheus + Grafana + 告警 + OTel 链路（Tempo）+ Loki 日志；C++（opentelemetry-cpp 1.30.0）与 C（手写 W3C + OTLP/HTTP JSON）服务均有 server span；compose 与 kind 均验证 |
| M6 kind + Istio + APISIX | ✅ 已部署并验证限流、网关熔断、异常检测（含 consecutiveGatewayErrors）、连接池溢出、重试、超时；集群内 Collector/Tempo/Loki/Grafana |
| M7 故障演练手册 | ✅ [docs/runbooks/](docs/runbooks/README.md)：线程转储（compose + kubectl debug）、outbox 积压 / DLQ、补偿、压测（集群内 k6 + APISIX 免限流消费者）、[数据层故障转移](docs/runbooks/ha-failover.md)（compose 与 kind 3 worker 均已实测） |
| M8 Kafka | ✅ compose：Kafka 4.4.0 KRaft + outbox Kafka relay + analytics 消费者，已验证回填 / 故障隔离 / 回放幂等 / 链路（[docs/kafka.md](docs/kafka.md)）；K8S：Strimzi 1.3.1 管理的 Kafka 4.3.2 + analytics（[deploy/k8s/README.md §9](deploy/k8s/README.md#9-kafka-旁路与-analyticsstrimzi)） |
| M9 告警与中间件完善 | ✅ 告警规则 66 条 K8S / 43 条 compose（`scripts/ci/check-alerts.sh`）、Alertmanager + 本地 webhook 接收器（[docs/runbooks/alerts.md](docs/runbooks/alerts.md)）；数据层在 compose（Patroni / Redis Cluster / RabbitMQ 3 / Kafka 3）与 kind（CloudNativePG / Redis STS / RabbitMQ Operator / Strimzi 3，1 控制面 + 3 worker）均已部署并做故障演练（[docs/middleware.md](docs/middleware.md)） |
| M10 微服务拆分 | ✅ 按服务自包含的目录与独立 CI、按 owner 的迁移账本、跨服务数据访问改为 gRPC / 事件、事件 JSON Schema（[docs/architecture.md](docs/architecture.md)） |

## 目录

见 [docs/architecture.md](docs/architecture.md#目录两层)：`contracts/`（契约）、`platform/`（平台库与数据库设施）、`services/<name>/`（自包含的服务）、`deploy/`（运行环境）、`e2e/`（跨服务测试）。

## 提交规范

[Conventional Commits 1.0.0](https://www.conventionalcommits.org/zh-hans/v1.0.0/)：`feat` / `fix` / `docs` / `build` / `refactor` / `test` / `chore` / `style`，scope 为服务或模块名。
