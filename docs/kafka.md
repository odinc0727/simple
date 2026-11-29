# M8：Kafka（4.4.0，KRaft）与 RabbitMQ 并存

## 结论先行

- **RabbitMQ 仍是业务主链路**：库存确认 / 释放、通知、支付 Saga 全部走 RabbitMQ（quorum 队列 + DLQ + 延迟重试）。
- **Kafka 是分析 / CDC 旁路**：order 的同一张 outbox 再投递一份到主题 `simple.order-events`，
  由 `analytics` 服务（Go，franz-go 消费组）按天聚合；Kafka 故障**不影响**下单与主链路。
- 版本：`apache/kafka:4.4.0`（2026-10 发布，Docker Hub 最新正式 tag），KRaft 模式（Kafka 4.x 已移除 ZooKeeper），
  Go 客户端 `github.com/twmb/franz-go v1.22.3`。
- 范围：compose 与 K8S（kind）都已部署并验证。K8S 用 Strimzi 1.3.1 管理 Kafka 4.3.2（KRaft 节点池），
  部署方式、验证结果与取舍见 [deploy/k8s/README.md §9](../deploy/k8s/README.md#9-kafka-旁路与-analyticsstrimzi)。

## 架构

```text
PlaceOrder ──事务──> order_svc.orders + order_svc.outbox(id=UUIDv7, status, kafka_published_at)
                                   │                               │
                RabbitMQ relay（status 游标）            Kafka relay（kafka_published_at 游标）
                FOR UPDATE SKIP LOCKED，多实例并发        advisory lock，单发送者；key=订单 id
                                   │                               │
                       simple.events (topic)               simple.order-events（6 分区，保留 7 天）
                  ┌────────┼─────────┐                             │
              inventory notification order(payment.*)      analytics（消费组 analytics）
                                                            → analytics_svc.inbox（event_id 去重）
                                                            → analytics_svc.order_events_daily
```

关键实现：

| 位置 | 内容 |
| --- | --- |
| `services/order/migrations/0014.2_kafka_outbox_analytics.sql`、`services/analytics/migrations/0014.3_kafka_outbox_analytics.sql` | outbox / 归档表加 `kafka_published_at`；部分索引；`ops.v_outbox_kafka_status`；`ops.archive_published_outbox_v2`；`analytics_svc` |
| `services/order/kafka_relay.go` | 批量读取未投递行 → `ProduceSync`（幂等生产者，acks=all，zstd）→ 同事务标记 |
| `services/analytics/main.go` | 消费组、`BlockRebalanceOnPoll` + 手动提交位移、批事务、inbox 去重、OTel consumer span |
| `platform/go/kafka.go` | 主题常量、客户端公共参数、Kafka 头的 OTel carrier |
| `deploy/compose/compose.yaml` | `kafka`（单节点 broker+controller）、`kafka-init`（建主题）、`analytics`（:8086） |

## 为什么这样设计（取舍）

### 为什么不把主链路换成 Kafka

| 需求 | RabbitMQ（现状） | Kafka |
| --- | --- | --- |
| 单条消息失败重试 / 毒消息隔离 | 原生：`x-delivery-limit` + DLX + 延迟重试（4.3+） | 无原生 DLQ；分区内一条卡住会阻塞后续（队头阻塞），需自建重试主题 |
| 按事件类型路由给不同消费者 | topic exchange 绑定即可 | 多主题或消费端过滤 |
| 每条消息独立确认 | 是 | 位移是"水位线"，只能提交连续前缀 |
| 长期保留、回放、多个独立下游 | 消费即删除（Streams 除外） | **强项**：按保留期回放，新消费组可从头读 |
| 大吞吐顺序日志 | 一般 | **强项** |

业务命令 / 事件（库存、支付 Saga）更需要"逐条失败处理"，分析 / 数仓 / 搜索索引更需要"可回放的有序日志"，
因此各取所长。代价：运维两套中间件（本仓库用 compose 单节点演示；生产需 ≥3 节点 KRaft controller quorum）。

### 为什么复用同一张 outbox（而不是双写或 Debezium）

- **不双写**：业务代码只写数据库一次，两个 relay 各自读同一行；不存在"写了 RabbitMQ 没写 Kafka"的业务事务不一致；
- **两个独立游标**：`status/published_at`（RabbitMQ）与 `kafka_published_at`（Kafka），互不阻塞；
- **对比 Debezium（基于 WAL 的 CDC）**：Debezium 不需要改应用，但需要 Kafka Connect 集群、逻辑复制槽
  （槽积压会撑爆 WAL 磁盘）、以及事件格式与表结构耦合。outbox relay 发出的是**领域事件**（与 RabbitMQ 同一 payload），
  更适合分析。若将来需要整库 CDC，可再引入 Debezium 的 Outbox Event Router（https://debezium.io/documentation/reference/stable/transformations/outbox-event-router.html）。
- **代价**：启用 Kafka 后，outbox 行要等两边都投递才能归档（`archive_published_outbox_v2(…, p_require_kafka => true)`）；
  Kafka 长时间不可用时 outbox 表会变大 → 告警 `OutboxKafkaBacklog`。

### 顺序与投递语义

- **分区内有序**：key = 订单 id，同一订单的 created / paid / cancelled 进入同一分区；
- **单发送者**：多个 order 副本时，`pg_try_advisory_xact_lock` 保证同一时刻只有一个 Kafka relay 发送
  （若像 RabbitMQ relay 那样 SKIP LOCKED 并发发送，同一订单的不同事件可能被两个实例乱序写入）；
  RabbitMQ 链路不依赖全局顺序（消费端按状态机 + inbox 处理），所以保留并发；
- **至少一次**：整批 acks=all 成功才标记；任一失败整批重发 → 消费端 `analytics_svc.inbox` 去重；
- **幂等生产者**（franz-go 默认开启）：broker 端按 producer id + 序号去掉重试产生的重复、保证分区内不乱序；
- **消费端**：一批记录在一个数据库事务内处理 → 提交事务 → `CommitRecords`；`BlockRebalanceOnPoll` 防止处理中途被收回分区。

## 验证记录（compose，2026-11-26 凌晨，UTC+8）

### 1. 历史回填

迁移后存量 9628 条 outbox 行 `kafka_published_at IS NULL`，relay 启动后不到 8 秒全部写入 Kafka：

```console
$ psql -c "select * from ops.v_outbox_kafka_status"
0||0
$ psql -c "select count(*) from analytics_svc.inbox"
9628
$ psql -c "select event_type, sum(events), sum(amount_cents) from analytics_svc.order_events_daily group by 1 order by 1"
order.cancelled|4|51600
order.created|9615|1888885750
order.paid|9|483740
$ kafka-consumer-groups.sh --describe --group analytics       # 6 个分区 LAG 全为 0，LOG-END 之和 = 9628
```

与业务库对账一致（orders：created 9602 + paid 9 + cancelled 4 = 9615 笔订单；paid 9、cancelled 4）。

### 2. 分区一致性与顺序

```console
-- 同一订单的事件是否落在多个分区（期望 0）
$ psql -c "select count(*) from (select o.aggregate_id from analytics_svc.inbox i join order_svc.outbox o on o.id=i.event_id
           group by 1 having count(distinct i.kafka_partition)>1) x"
0
-- 同一订单按 offset 排序后 event_id（UUIDv7）是否倒序（期望 0）
0
```

### 3. Kafka 故障：主链路不受影响

```console
$ docker compose stop kafka                        # 03:05:36
order 201 ×3                                        # 下单照常
readyz: {"postgres":"ok","rabbitmq":"ok"}           # Kafka 不参与 order 就绪检查
rabbit outbox: published:9631                       # RabbitMQ 链路照常投递
kafka backlog: 3 oldest 6s
outbox_kafka_failed_batches_total 2
outbox_kafka_pending 3
analytics readyz: 503                               # analytics 自身就绪检查包含 kafka
$ docker compose start kafka                        # 03:05:43
kafka backlog 0 at 03:05:48                         # 5 秒内追平；analytics inbox 9631，readyz 200
```

### 4. 位移重置回放（幂等）

```console
$ docker compose stop analytics
$ kafka-consumer-groups.sh --group analytics --topic simple.order-events --reset-offsets --to-earliest --execute
$ docker compose up -d analytics
before: 9631/1889432790     after: 9631/1889432790          # 聚合结果不变
analytics_events_total{event_type="order.created",result="duplicate"} 9618
analytics_events_total{event_type="order.paid",result="duplicate"} 9
analytics_events_total{event_type="order.cancelled",result="duplicate"} 4
```

### 5. 归档等待两边投递

```sql
BEGIN;
UPDATE order_svc.outbox SET kafka_published_at = NULL WHERE id IN (SELECT id FROM order_svc.outbox ORDER BY id LIMIT 5);
CALL ops.archive_published_outbox_v2(interval '0 seconds', true, 0);   -- 14003（共 14008 条已投递 RabbitMQ）
SELECT count(*) FROM order_svc.outbox;                                  -- 5：未写入 Kafka 的行留在 outbox
ROLLBACK;
```

### 6. 链路追踪（Tempo）

`e2e/verify-tracing.sh` 现要求 10 个服务（含 analytics）都有 span：TRACING OK。同一 trace 中：

```text
analytics:process order.created[kafka] <- order:publish order.created[kafka] <- order:OrderService/PlaceOrder <- bff:grpc PlaceOrder <- bff:POST
analytics:process order.paid[kafka] <- order:publish order.paid[kafka] <- order:process payment.succeeded[rabbitmq]
    <- payment-adapter:publish payment.succeeded[rabbitmq] <- payment-adapter:POST /v1/payments/callback <- bff:POST
```

## 演练中发现并修复的问题

1. **franz-go 投递超时按记录 Timestamp 计算**：relay 把 `Record.Timestamp` 设为事件创建时间，
   同时设置了 `RecordDeliveryTimeout(30s)` → 回填历史事件时整批立即失败
   `records have timed out before they were able to be produced`。去掉该选项，改由 `ProduceSync` 的 context 控制超时。
2. **消费者停机卡死**：启用 `BlockRebalanceOnPoll` 后，ctx 取消返回时没有 `AllowRebalance()`，
   `Close()` 离开消费组时等待再均衡放行 → `docker compose stop` 卡满宽限期被 SIGKILL，消费组保持 Stable，
   位移重置失败（`Assignments can only be reset if the group 'analytics' is inactive`）。修复后停机 3 秒（=摘流量等待）完成，组状态立即变为 Empty。

## 运维速查

```console
# 主题 / 消费组
docker compose exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic simple.order-events
docker compose exec kafka-1 /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group analytics
# 看几条消息（含头）
docker compose exec kafka-1 /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server localhost:9092 \
  --topic simple.order-events --from-beginning --max-messages 3 --formatter-property print.key=true --formatter-property print.headers=true
# 实测输出（头 / key / value）：
# event-type:order.created,message-id:01a213d5-5569-…,created-at-ms:1795629077865,content-type:application/json,
#   traceparent:00-78aca1d0e303615f1d38c77964563c44-37f8f03b6cec7389-01  01a213d5-543b-75b2-…  {"items": [...], ...}
# 积压
curl -s localhost:8081/debug/outbox | jq .kafka
curl -s localhost:8081/metrics | grep outbox_kafka_
```

## 未做 / 后续

- ~~K8S 部署 Kafka 与 analytics~~：已用 Strimzi 完成（见上）；
- ~~Kafka broker 指标~~：K8S 已由 Strimzi Metrics Reporter 暴露（:9404，告警组 `kafka-broker`）；compose 的 `apache/kafka` 镜像仍只有 Kafka Exporter 的消费组 / 主题指标；
- Schema 管理（Avro/Protobuf + Schema Registry）——当前 payload 为 JSON，与 RabbitMQ 相同；
- 多节点：`replication.factor=3`、`min.insync.replicas=2`，内部主题副本数同步调整。
