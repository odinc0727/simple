# 运维手册（Runbooks）

每份手册都包含：**现象 → 判断 → 处置命令 → 验证**，命令与输出均在本仓库环境中实际执行过
（compose：`deploy/compose/compose.yaml`；K8S：kind 集群 `simple`，见 `deploy/k8s/README.md`），
输出为当时的真实结果（时间均为 UTC，日志原样保留）。

| 手册 | 场景 |
| --- | --- |
| [thread-dumps.md](thread-dumps.md) | 各语言服务的线程 / 协程 / goroutine 转储：compose 与 K8S（`kubectl debug` 临时容器） |
| [outbox-dlq.md](outbox-dlq.md) | Outbox 积压（RabbitMQ 宕机）、毒消息与死信队列的排查 / 重放 / 清理、队列参数迁移 |
| [compensation.md](compensation.md) | 补偿流程：支付失败取消订单、下单落库失败释放预占、预占 TTL 兜底 |
| [alerts.md](alerts.md) | 每条 Prometheus 告警的含义与处置、Alertmanager / 通知接收、告警演练记录 |
| [backup-restore.md](backup-restore.md) | PostgreSQL 每日备份（CronJob / 脚本）、恢复演练、灾难恢复步骤 |
| [load-testing.md](load-testing.md) | k6 压测：compose 直压 / K8S 集群内 Job（经入口网关 → APISIX，免限流消费者；仅 K8S 有 APISIX） |
| [ha-failover.md](ha-failover.md) | 数据层集群故障演练：k6 负载下硬杀 PG 主库 / Redis 主节点 / RabbitMQ 节点 / Kafka broker，记录切换耗时、失败请求、消息丢失与重复 |

约定：

- compose 命令前缀 `C="docker compose -f deploy/compose/compose.yaml"`（box 上需 `sudo`）。
- K8S 命令前缀 `K=kubectl`，命名空间 `simple`（应用）、`gateway`（APISIX）、`observability`。
- 通用脚本：`scripts/threaddump.sh`、`scripts/dlq.sh`、`scripts/smoke.sh`、`scripts/verify-tracing.sh`、`scripts/alerts-drill.sh`、`scripts/pg-backup.sh`。
