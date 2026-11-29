# Outbox 积压 与 死信队列（DLQ）

消息链路：业务事务内写 `<svc>.outbox` → relay 发布到 RabbitMQ `simple.events`（publisher confirms）→
各消费者 quorum 队列 `<consumer>.<name>-events` → 失败超过 `x-delivery-limit=5` → `simple.events.dlx` → `<queue>.dlq`。
消费端用 `<svc>.inbox`（event_id 唯一）实现幂等，因此**重复投递 / 重放是安全的**。

## 1. Outbox 积压（RabbitMQ 不可用）

### 现象 / 告警

- 指标 `outbox_oldest_pending_age_seconds` 持续上升，触发告警 `OutboxBacklog`（`deploy/compose/prometheus/alerts.yml`；DLQ 非空触发 `DeadLetterQueueNotEmpty`）；
- `outbox_messages{status="pending"}` 增长；order `/readyz` 返回 `"rabbitmq": "rabbitmq connection closed"`；
- **下单仍然成功**（outbox 与订单同库同事务，MQ 故障不影响写入）——这正是 outbox 模式的意义。

### 判断（实测：compose 中 `docker compose stop rabbitmq` 后下 3 单）

```console
$ curl -s localhost:8081/readyz
{ "postgres": "ok", "rabbitmq": "rabbitmq connection closed" }

$ psql -c "select source,status,messages,max_attempts,oldest_age_seconds from ops.v_outbox_status where status<>'published'"
order_svc|pending|3|0|15

$ curl -s localhost:8081/metrics | grep -E '^outbox_(messages|oldest)'
outbox_messages{status="dead"} 0
outbox_messages{status="pending"} 3
outbox_oldest_pending_age_seconds 14

$ curl -s localhost:8081/debug/outbox     # 同一视图 + 后台任务（ops.jobs）最近一次执行结果
```

`attempt_count` 仍为 0：relay 检测到连接断开时不会去"尝试发布"，不会把消息白白推向 dead。

### 处置

恢复 broker 即可，relay 自动重连并按 `created_at` 顺序补发：

```console
$ docker compose start rabbitmq          # 02:38:05 启动
pending after recovery: 0 at 02:38:10    # 5 秒内排空
order_svc|published|9026
```

若 outbox 中出现 `status='dead'`（超过最大尝试次数，例如消息体过大被 broker 拒绝），排查 `last_error` 后重置：

```sql
SELECT id, event_type, attempt_count, last_error FROM order_svc.outbox WHERE status = 'dead';
UPDATE order_svc.outbox SET status = 'pending', attempt_count = 0, available_at = now() WHERE id = '<id>';
```

## 2. 毒消息与 DLQ

### 背景：RabbitMQ 4.3+ 的行为变化（本仓库演练中发现并修复）

自 RabbitMQ 4.3 起，quorum 队列的 `delivery-count`（与 `x-delivery-limit` 比较）**只在真正的失败时增加**：
`basic.reject`、连接/通道异常断开、AMQP 1.0 `modified(delivery-failed=true)`；
**`basic.nack(requeue=true)` 不再计数**（https://www.rabbitmq.com/docs/quorum-queues#when-is-delivery-count-incremented）。

旧代码用 `Nack(requeue=true)`，注入一条非法 JSON 后的实测结果：inventory 在 **2 分钟内重投约 61,255 次**（日志 `handler failed, nack for redelivery`），
消息永远到不了 DLQ，并持续消耗 CPU。修复（commit `fix(messaging)`）：

1. Go / Python 消费者失败一律 `Reject(requeue=true)` / `msg.reject(requeue=True)`；
2. 新增策略 `consumer-queues-delayed-retry`（`definitions.json`）：`delayed-retry-type=failed`，
   延迟 = `1s × delivery-count`、上限 10s（https://www.rabbitmq.com/docs/quorum-queues#delayed-retry，4.3+）；
3. 每个消费队列设置 `x-dead-letter-routing-key=<queue>`，DLQ 只以队列名绑定 DLX。
   旧拓扑中 DLQ 以 `order.created` 等业务 key 绑定 topic DLX，实测**一条毒消息会同时进入所有消费者的 DLQ**（inventory.order-events.dlq 与 notification.order-events.dlq 各 2 条），排查与重放都会出错。

修复后的实测（毒消息 `poison-001`，日志节选）：

```text
18:40:56.96 reject for redelivery message_id=poison-001 delivery_count=1
18:40:58.96                                              delivery_count=2   (+2s)
18:41:01.96                                              delivery_count=3   (+3s)
18:41:05.96                                              delivery_count=4   (+4s)
18:41:10.97                                              delivery_count=5   (+5s) → 死信
```

### 工具：`scripts/dlq.sh`（RabbitMQ 管理 HTTP API）

```console
$ scripts/dlq.sh list
queue                                    messages consumers
inventory.order-events                          0         1
inventory.order-events.dlq                      1         0
notification.order-events                       0         1
notification.order-events.dlq                   2         0
order.payment-events                            0         1
...
$ scripts/dlq.sh peek notification.order-events.dlq      # 不移除（reject_requeue_true）
---
message_id : poison-002  type: order.created
routing_key: notification.order-events  original: ['order.created']
dead reason: delivery_limit  from queue: notification.order-events  count: 1
payload    : {not json
---
message_id : 01a21405-9236-7642-aee5-fbb315478e8e  type: order.created
routing_key: notification.order-events  original: ['order.created']
dead reason: delivery_limit  from queue: notification.order-events  count: 1
payload    : {"items": [...], "order_id": "01a21405-91f7-7bed-bcc3-28aa2c0ddb23", ...}
```

K8S：`kubectl -n simple port-forward svc/rabbitmq 15673:15672` 后 `RABBITMQ_API=http://localhost:15673/api scripts/dlq.sh list`（已实测）。

### 演练：下游故障 → DLQ → 修复 → 重放（compose 实测）

1. 制造"暂时性"故障：让 notification 写通知表失败（只是演练手段）：
   ```sql
   ALTER TABLE notification_svc.notifications ADD CONSTRAINT drill_block CHECK (false) NOT VALID;
   ```
2. 下单 `01a21405-91f7-…`：inventory 正常预占（`confirmed`），notification 失败 5 次后进入自己的 DLQ；
   同时注入的毒消息 `poison-002` 在两个消费者各自的 DLQ 中各 1 条。
3. 修复根因并处理 DLQ：
   ```console
   $ psql -c "ALTER TABLE notification_svc.notifications DROP CONSTRAINT drill_block"
   $ scripts/dlq.sh purge inventory.order-events.dlq        # 只有毒消息，确认后清理
   purged inventory.order-events.dlq
   $ scripts/dlq.sh replay notification.order-events.dlq
   backup: diagnostics/out/dlq-notification.order-events.dlq-20261126-024452.json
   replayed message_id=poison-002 queue=notification.order-events routed=True
   replayed message_id=01a21405-9236-7642-aee5-fbb315478e8e queue=notification.order-events routed=True
   replayed 2 message(s)
   ```
4. 验证：真实事件被处理（**沿用原 trace_id**，Tempo 中与原下单链路相连），毒消息再次失败 5 次后回到 DLQ，确认后 purge：
   ```console
   $ psql -c "select template, created_at from notification_svc.notifications where order_id='01a21405-91f7-…'"
   order_created|2026-11-25 18:44:52.861619+00
   notification-1 | "msg": "notification sent", "trace_id": "579c7b61fb8569578dd0674ce732e8c6", "event_id": "01a21405-92…"
   $ scripts/dlq.sh peek notification.order-events.dlq | grep message_id
   message_id : poison-002  type: order.created
   ```

重放规则：

- `replay` 经默认交换机投回 `x-first-death-queue`（只投给失败的那个消费者，不会再扇出给已成功的消费者）；
- 取出前先把消息写入 `diagnostics/out/dlq-<queue>-<ts>.json`，发布失败时可人工补发（备份写失败则不取出——实测目录权限错误时消息原样留在 DLQ）；
- 去掉 `x-death` 等 `x-*` 头、加 `replayed-from`，重放视为全新投递（重新获得 5 次机会）；
- **先修根因再重放**，否则消息会再次进入 DLQ。

## 3. 队列参数变更 / 迁移

RabbitMQ 不允许修改已存在队列的参数：重新声明时参数不同会得到 `PRECONDITION_FAILED`，连接被关闭。
本次新增 `x-dead-letter-routing-key` 即属此类，迁移步骤（compose 与 K8S 均已实测）：

1. **先停掉所有声明该队列的消费者**（否则旧版本会立即以旧参数重建队列——K8S 实测：滚动更新期间旧 notification Pod 重建了旧队列，新 Pod `/readyz` 一直 503，rollout 超时）；
2. 确认队列已排空（`scripts/dlq.sh list`），删除队列及其 DLQ：
   `rabbitmqctl delete_queue notification.order-events`（或 `DELETE /api/queues/%2F/<q>`）；
3. 启动新版本消费者，由其按新参数声明。K8S：`kubectl scale deploy/notification --replicas=0` → 删除 → `--replicas=1`。

能用**策略**表达的参数（如 delayed-retry、delivery-limit）优先用策略，可在线修改、无需迁移。

## 4. 连接恢复

RabbitMQ 重启后各消费者自动重连（compose 两轮 stop/start 实测）：

- Go（order、inventory）：`Broker.Consume` 指数退避重连（1s → 15s）；
- Python（notification）：显式重连循环 + 10s 连接超时；`/readyz` 在断线期间返回 `503 rabbitmq`，恢复后 8–12s 内回到 `ok`；
- C（payment-adapter relay）：relay 线程检测连接失败后重连，期间 outbox 积压（见第 1 节）。

## 5. 保留策略：outbox 归档、inbox 清理、归档分区

`ops.run_retention()` 最早在 [0026.3_retention.sql](../../platform/db/migrations/0026.3_retention.sql) 引入（当时硬编码了各服务的表，由 order 服务调用）。
拆分为微服务后改为**注册表驱动**（[0027_maintenance_registry.sql](../../platform/db/migrations/0027_maintenance_registry.sql)）：
各服务在自己的迁移里调用 `ops.register_outbox / register_inbox / register_partitioned` 登记自己的表，
平台维护进程 [platform/db/maintenance](../../platform/db/maintenance/main.go)（角色 `maintenance_svc`）每分钟调用一次过程，
过程按 `ops.outbox_registry / ops.inbox_registry / ops.partition_registry` 执行，彼此不知道对方的表。
每次调用每类最多处理 5000 行（有界的单个短事务），积压多时靠周期调用逐步追平。

| 对象（登记方） | 规则 | 默认保留 | 为什么 |
|---|---|---|---|
| `order_svc.outbox`（order，只登记 outbox 不登记归档） | 已投递（启用 Kafka 时两边都已投递）→ `order_svc.outbox_archive`，由 **order 服务自己**调用 `order_svc.archive_published_outbox` | 1 天 | 是否等 Kafka 投递取决于 order 自己的配置，平台不该知道 |
| `payment_svc.outbox`（payment-adapter，登记了归档表） | `status='published'` 且 `published_at` 超过保留期 → `payment_svc.outbox_archive`（按月分区） | 1 天 | pending / dead 行不动 |
| 四张 inbox（order / inventory / notification / analytics 各自登记） | `received_at` 超过保留期的行删除 | 14 天（`register_inbox` 的 `p_keep` 可单独指定） | inbox 是去重窗口：Kafka 主题保留 7 天，analytics 位点重置到 earliest 会重读 7 天内的事件，取 2 倍余量 |
| `ops.jobs`（平台） | `started_at` 超过保留期删除 | 14 天 | 每个任务每分钟一行 |
| `order_svc.outbox_archive`、`payment_svc.outbox_archive` | 整月早于“当月 − keep_months”的分区 DETACH + DROP | 3 个完整月 + 当月 | 整月删分区不产生死元组 |
| `order_status_history` 与两张归档表 | 提前补建分区 | 当月 + 未来 3 个月 | `order_status_history` 的 keep_months 为 NULL：永久保留 |

保留期在注册表里（服务迁移登记时给出）；临时需要不同的 inbox / jobs 保留期时直接调用：
`CALL ops.run_retention(p_inbox_keep => interval '30 days')`（以 `app_owner` 或 `maintenance_svc` 执行）。

### 观察
- `select job_name, status, started_at, affected, detail from ops.jobs where job_name = 'ops.retention' order by started_at desc limit 5`
  ——`detail` 是过程返回的 JSON 报告（各类处理行数、删除的分区、`errors`）。
- 指标（maintenance 的 `/metrics`，compose 端口 8087）：`ops_retention_rows_total{target}`（target = `outbox_archived_<source>` / `inbox_<consumer>` / `jobs`）、
  `ops_retention_partitions_created_total`、`ops_retention_partitions_dropped_total`、
  `ops_retention_last_success_timestamp_seconds`、`ops_retention_errors_total`；告警 RetentionJobStale / RetentionJobErrors。
- 表行数：`pg_stat_user_tables_n_live_tup{relname=~"outbox|inbox"}`（postgres_exporter）。

### 实测（compose，2026-11-27，事务内造数后回滚；拆分前的实现，归档表当时在 ops schema）
- 7000 行超过 1 天的已投递 payment outbox + 10 行新行：第 1 次调用归档 5000 行、第 2 次 2000 行、第 3 次 0 行，新行保留；
  归档行全部落在 `ops.payment_outbox_archive_p202611`。
- notification inbox 40.8 万行（其中 8000 行 20 天前）：取一批过期主键走 `notification_inbox_type_received_idx` 的跳跃扫描
  （`Index Searches: 5`，0.9 ms）；一次 `run_retention` 删 5000 行耗时 34 ms。
- 人为建的 2026-06 归档分区（早于截止月 2026-08-01）被 DETACH + DROP。
- `order_svc` 角色可以执行过程，但直接 `SELECT payment_svc.outbox` 被拒绝（`permission denied for schema payment_svc`）。
- 拆分后的回归：`platform/db/maintenance/ci.sh it` 在全新迁移的库上以 `maintenance_svc` 调用，验证 payment outbox 归档、
  analytics inbox 清理、补回被删的 `order_status_history` 下月分区，并确认该角色直接读 `payment_svc.outbox` 被拒绝。

### 补分区失败（RetentionJobErrors，`errors` 里有 `… would be violated by some row`）
说明 DEFAULT 分区里已有落在新月份范围内的行（任务停过太久）。在维护窗口里执行。compose 上用回滚事务实测：删掉 2026-12 分区、往 DEFAULT 写一行 12 月的数据后，
`ensure_monthly_partitions` 报 `updated partition constraint for default partition … would be violated by some row`；
执行下面这段后分区补建成功，那一行落回对应月份的分区（实测时表在 ops schema；0027 起 order 的归档表是 `order_svc.outbox_archive`，
payment 的是 `payment_svc.outbox_archive`，把下面的表名换成报错里的那张即可）：
```sql
BEGIN;
SET ROLE app_owner;
CREATE TEMP TABLE moved (LIKE order_svc.outbox_archive) ON COMMIT DROP;
WITH d AS (DELETE FROM order_svc.outbox_archive_default
           WHERE created_at >= date_trunc('month', now()) RETURNING *)   -- 当月及以后本应有自己的分区
INSERT INTO moved SELECT * FROM d;
SELECT ops.ensure_monthly_partitions('order_svc.outbox_archive', 0, 3);
INSERT INTO order_svc.outbox_archive SELECT * FROM moved;
COMMIT;
```
文档：分区维护 https://www.postgresql.org/docs/current/ddl-partitioning.html#DDL-PARTITIONING-DECLARATIVE-MAINTENANCE

