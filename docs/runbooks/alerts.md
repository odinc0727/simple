# 告警处置手册（Alerts）

告警规则：K8S `deploy/k8s/monitoring/alerts.yml`，compose `deploy/compose/prometheus/alerts.yml`（同名分组的告警名两边一致，
`scripts/ci/check-alerts.sh` 校验）。通知链路：Prometheus → Alertmanager → webhook → `alert-sink`（本地接收端，`deploy/alert-sink/`）。
每条告警的 `annotations.runbook` 指向本文同名小节。

| 入口 | compose | K8S（kind） |
| --- | --- | --- |
| Prometheus 告警页 | http://localhost:9090/alerts | http://localhost:19090/alerts |
| Alertmanager | http://localhost:9093 | `kubectl -n monitoring port-forward svc/prometheus-alertmanager 19093:9093` |
| 收到的通知 | `curl localhost:9096/alerts` | `kubectl -n monitoring port-forward svc/alert-sink 19096:8080` 后 `curl localhost:19096/alerts` |
| Grafana | Alerting → 数据源 Alertmanager | 同左（http://localhost:13000） |

文档：告警规则 https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/ ，
Alertmanager https://prometheus.io/docs/alerting/latest/alertmanager/ ，
静默 `amtool silence add` https://github.com/prometheus/alertmanager#amtool 。

严重级别：**critical** 影响下单或可能丢数据，立即处理；**warning** 退化 / 积压；**info** 提示。
演练脚本：`e2e/drills/alerts-drill.sh {compose|k8s}`（见文末“演练记录”）。

---

## services —— 业务服务

### ServiceDown
Prometheus 连续 1 分钟抓取失败。compose：`$C ps` 看容器状态，`$C logs --tail=100 <svc>`；
K8S：`kubectl -n <ns> describe pod <pod>`、`kubectl logs <pod> -c <container> --previous`。
常见原因：进程崩溃 / OOM、启动卡在依赖（看 `/readyz` 返回的 problems）、指标端口变更。恢复后告警自动 resolved。

### GrpcServerErrorRate
gRPC 服务端返回 `Unknown/Internal/Unavailable/DeadlineExceeded/DataLoss/Unimplemented` 的比例 > 5%（业务拒绝不计）。
按 `code`、`method` 拆分：`sum by (method, code) (rate(grpc_server_handling_seconds_count{app="<app>"}[5m]))`；
在 Grafana Tempo 中按服务筛选 `status=error` 的 span 定位下游（数据库、RabbitMQ、bRPC 依赖）。

### GrpcServerLatencyHigh
gRPC p95 > 500ms。先看是否全部方法变慢（资源 / 数据库）还是单个方法（慢查询）：
`histogram_quantile(0.95, sum by (method, le) (rate(grpc_server_handling_seconds_bucket[5m])))`；
数据库侧看 `pg_stat_activity_max_tx_duration`、`PostgresLockWaitsHigh`，必要时 `scripts/threaddump.sh` 抓 goroutine。

### BrpcServerErrorRate
C++ bRPC 服务错误率 > 5%。直接访问内置页面：`/status`、`/vars/rpc_server_*_error`、`/rpcz`
（https://brpc.apache.org/docs/builtin-services/status/ ）。K8S 经 `kubectl port-forward deploy/<svc> <port>`。

### GraphQLErrorRate
BFF GraphQL 错误比例 > 5%。`sum by (path, phase) (rate(graphql_envelop_error_result[5m]))` 找出出错字段；
BFF 日志（Loki `{service_name="bff"}`）含 trace_id，可跳转 Tempo 查看下游调用。

### GraphQLLatencyHigh
GraphQL HTTP p95 > 1s。看 `graphql_envelop_phase_execute_bucket` 是否是执行阶段慢，再查对应 resolver 的下游（order / recommendation）。

### BffInventoryDegraded
BFF 调 inventory `GetAvailability` 失败（超时 300ms / 不可用），商品可售量按 0 返回（[availability.ts](../../services/bff/src/availability.ts)）。
页面不报错，但所有商品显示缺货；下单不受影响（order 仍以 inventory 的预占为准，不会超卖）。规则在
[services/bff/deploy/alerts.compose.yml](../../services/bff/deploy/alerts.compose.yml)。
先看 inventory 是否 ServiceDown / `GrpcServerLatencyHigh`，再看 BFF 日志里的 `inventory degraded` 原因（`Deadline exceeded` = 慢，
`UNAVAILABLE` / `ECONNREFUSED` = 不可达）。inventory 恢复后 BFF 的 gRPC 通道自动重连，计数停止增长、告警在 2 分钟后消失。

### OrderDegradationHigh
下单走降级路径（风控 / 定价依赖失败）的比例 > 10%。检查 risk、pricing、promotion 是否 ServiceDown 或熔断（IstioCircuitBreakerOverflow）。

## messaging —— Outbox 与 RabbitMQ

### OutboxBacklog
最老的待发布 outbox 消息等待 > 30s：relay 无法把事件发布到 RabbitMQ。处置见 [outbox-dlq.md §1](outbox-dlq.md)；
`select * from ops.v_outbox_status where status<>'published'`。RabbitMQ 恢复后 relay 自动补发。

### OutboxKafkaBacklog
outbox → Kafka 旁路积压 > 120s（不影响下单，但 outbox 行无法归档）。检查 Kafka（KafkaBrokersDown）与 order 日志中的 `kafka relay` 错误，见 [docs/kafka.md](../kafka.md)。

### OutboxDeadMessages
outbox 消息超过重试上限被标记 dead，事件不会再自动投递。查看 `last_error` 后修复原因，再按 [outbox-dlq.md](outbox-dlq.md) 重置为 pending。

### DeadLetterQueueNotEmpty
消费者对某条消息达到投递上限（`x-delivery-limit`）后进入 `<queue>.dlq`。`scripts/dlq.sh list` / `peek <dlq>` 查看原因，
修复消费者后 `replay`，或确认无用后 `purge`（[outbox-dlq.md §2](outbox-dlq.md)）。清空后告警 resolved。

### RetentionJobStale
平台维护进程 maintenance（[platform/db/maintenance](../../platform/db/maintenance/main.go)）每分钟调用一次 `ops.run_retention()`
（[0027_maintenance_registry.sql](../../platform/db/migrations/0027_maintenance_registry.sql)），
超过 15 分钟没有一次成功（再持续 5 分钟）就告警。停了的后果：inbox / payment outbox / `ops.jobs` 只增不减，
分区不再提前补建。先看 maintenance 是否在跑（ServiceDown）和日志里的 `retention run failed`，
再查 `select * from ops.jobs where job_name='ops.retention' order by started_at desc limit 5`。处置见 [outbox-dlq.md §5](outbox-dlq.md)。

### RetentionJobErrors
`ops.run_retention()` 报错，或返回的报告里 `errors` 非空（最常见：DEFAULT 分区里已有落在新月份范围内的行，补分区失败）。
原因在 `ops.jobs` 的 `detail`（完整 JSON 报告）。处置见 [outbox-dlq.md §5](outbox-dlq.md)。

### UnroutedMessages
有消息发布到 `simple.events` 但没有任何绑定匹配，被 alternate exchange 收进 `simple.events.unrouted`。
通常是新事件类型缺少绑定或 routing key 拼写错误：`scripts/dlq.sh peek simple.events.unrouted` 查看 routing key，
在 `deploy/compose/rabbitmq/definitions.json` 补绑定（https://www.rabbitmq.com/docs/ae ）。

### RabbitMQQueueBacklog
非死信队列待消费消息 > 1000 持续 5 分钟：消费者变慢或数量不足。看 `rabbitmq_queue_consumer_utilisation`，扩容消费者或排查慢处理。

### RabbitMQQueueNoConsumers
业务队列没有消费者（消费者服务全部停止 / 断连）。消息仍在队列中不会丢，恢复对应服务即可（inventory / notification / order / payment-adapter）。

### RabbitMQResourceAlarm
内存或磁盘水位告警，broker 阻塞所有发布者（outbox 随之积压）。`rabbitmq-diagnostics status`、`rabbitmq-diagnostics alarms`；
处理积压队列、扩内存 / 磁盘（https://www.rabbitmq.com/docs/alarms ）。

### RabbitMQDown
RabbitMQ 指标消失。compose `$C ps rabbitmq`；K8S `kubectl -n simple get pod rabbitmq-0`、`kubectl logs rabbitmq-0 -c rabbitmq`。

## kafka —— Kafka 与消费 lag

### KafkaConsumerLagHigh
消费组落后 > 100 条：analytics 停止或变慢。`kubectl -n simple get deploy analytics`、analytics 日志；
`kafka-consumer-groups.sh --describe --group <group>` 查看各分区 lag。恢复后 lag 归零、告警 resolved（analytics 按 event_id 幂等去重，可安全重放）。

### KafkaBrokersDown
Kafka Exporter 看不到 broker（或 exporter 自身不可用）。K8S：`kubectl -n kafka get kafka,pods`、Strimzi operator 日志；compose：`$C ps kafka kafka-exporter`。

### KafkaUnderReplicatedPartitions
分区副本不足（单 broker 演示环境 replication.factor=1，不会触发；多 broker 时代表有 broker 掉线或复制跟不上）。

## kafka-broker —— Kafka broker 指标（仅 K8S）

### KafkaOfflinePartitions
分区无 leader，读写失败。检查 broker Pod、KRaft controller 日志（https://kafka.apache.org/documentation/#monitoring ）。

### KafkaActiveControllerMissing
活动 controller 数不为 1：KRaft quorum 失效或脑裂。检查 controller 节点（本项目 dual-role 节点）与 `__cluster_metadata` 日志。

### StrimziReconciliationFailures
Cluster Operator 调和 Kafka / KafkaNodePool / KafkaTopic 失败：配置变更（版本、资源、topic 参数）没有生效。
`kubectl -n kafka logs deploy/strimzi-cluster-operator | grep -i error`，`kubectl -n kafka describe kafka simple-kafka` 看 status.conditions。

### StrimziCertificateExpiringSoon
Strimzi 自管证书剩余不足 21 天（正常在到期前 30 天自动续期）。检查 Operator 是否运行、`Kafka` 资源的 `clusterCa` / `clientsCa` 配置
（https://strimzi.io/docs/operators/latest/deploying#security-certificate-renewal-str ）。

## postgres —— PostgreSQL

### PostgresDown
postgres_exporter 报 `pg_up=0`（数据库不可达）或 exporter 自身消失。exporter 连的是读写入口（compose `postgres:5432` → HAProxy → 主库；
K8S CNPG 实例自带导出器），所以单个副本宕机不会触发它，主库切换期间可能短暂触发。
K8S `kubectl -n simple get cluster postgres` / `kubectl cnpg status postgres`，compose `docker compose exec pg-0 patronictl -c /etc/patroni/patroni.yml list`；
所有服务的 `/readyz` 会同时报 postgres。同时看 [PostgresNoPrimary](#postgresnoprimary)。

### PostgresConnectionsHigh
连接数 > max_connections 的 80%。`select usename, application_name, state, count(*) from pg_stat_activity group by 1,2,3 order by 4 desc`，
查连接泄漏或连接池过大；角色级 `CONNECTION LIMIT` 可限制单个服务。

### PostgresDeadlocks
5 分钟内出现死锁。数据库日志含 `deadlock detected` 与双方语句；修复加锁顺序（如按主键排序后 `FOR UPDATE`）。

### PostgresLongTransaction
存在运行 > 5 分钟的事务：阻塞 vacuum、持有锁。`select pid, now()-xact_start, state, query from pg_stat_activity order by 2 desc nulls last`，
必要时 `select pg_cancel_backend(pid)` / `pg_terminate_backend(pid)`。

### PostgresLockWaitsHigh
锁数量 > 500 持续 5 分钟。`select * from pg_locks where not granted`，结合 `pg_blocking_pids(pid)` 找阻塞源。

### PostgresDeadTuplesHigh
表死元组 > 1 万且占比 > 20% 持续 15 分钟：autovacuum 跟不上（常见于 outbox 这类高频更新表）。
看 `last_autovacuum`；长事务会阻止清理；可对该表调小 `autovacuum_vacuum_scale_factor`
（https://www.postgresql.org/docs/current/routine-vacuuming.html ）。

### PostgresReplicationLag
副本回放延迟 > 30s。K8S 由各 CNPG 副本上报；compose 的 postgres_exporter 只连主库，延迟看 Patroni 指标
`patroni_xlog_location - patroni_xlog_replayed_location` 或 `patronictl list` 的 Lag 列。常见原因：副本 I/O 慢、主库大批量写入、长查询冲突
（`hot_standby_feedback`）。同步副本延迟过大会拖慢主库提交。

## gateway —— Gateway API 入口网关与 APISIX（仅 K8S）

入口链路：127.0.0.1:18080 → NodePort 30080 → Istio 入口网关（Gateway `simple-ingress`，Deployment `simple-ingress-istio`）→ HTTPRoute `apisix` → APISIX → bff / web。见 [deploy/k8s/README.md](../../deploy/k8s/README.md)。

### ApisixDown
APISIX 指标消失：`kubectl -n gateway get pods`、`kubectl -n gateway logs deploy/apisix -c apisix`。

### Apisix5xxRate
网关 5xx 比例 > 5%：上游（bff）故障或 api-breaker 熔断。`sum by (code, route) (rate(apisix_http_status[5m]))`；配合 Istio5xxRate 看是网关还是上游。

### IngressGatewayDown
没有存活的入口网关副本，18080 整体不可用。`kubectl -n gateway get gateway simple-ingress`（看 `PROGRAMMED` 与 status.conditions）、
`kubectl -n gateway get deploy,pod -l gateway.networking.k8s.io/gateway-name=simple-ingress`、`kubectl -n istio-system logs deploy/istiod | grep -i gateway`。
Deployment 由 istiod 按 Gateway 生成，不要手工改它，改 ConfigMap `simple-ingress-options`（[ingress.yaml](../../deploy/k8s/gateway/ingress.yaml)）。

### IngressGateway5xxRate
入口网关返回的 5xx 比例 > 5%。`sum by (destination_workload, response_code, response_flags) (rate(istio_requests_total{reporter="source",source_workload="simple-ingress-istio"}[5m]))`：
`destination_workload="apisix"` 是 APISIX 返回的（再看 Apisix5xxRate）；`unknown` + `response_flags` 为 `UH`（无健康端点）/ `UF`（连不上）/ `UT`（超时）
是入口网关到 APISIX 这一跳的问题，查 `kubectl -n gateway get pod -l app=apisix` 与 `istioctl -n gateway proxy-config endpoints deploy/simple-ingress-istio | grep apisix`。

### ApisixLatencyHigh
网关请求 p95 > 1s。对比 `type="upstream"` 的延迟判断是网关自身还是上游慢。

### ApisixRateLimitingHigh
超过一半请求被 429 限流（info）：压测或异常客户端。压测请使用免限流消费者（[load-testing.md](load-testing.md)）。

## istio —— 服务网格（仅 K8S）

### Istio5xxRate
服务端 sidecar 报告的 5xx 比例 > 5%。`istioctl proxy-status`；按 `response_flags` 区分（`UO` 熔断、`UF` 连接失败、`URX` 重试耗尽）。

### IstioLatencyHigh
服务端 p95 > 1s。结合 Tempo 链路定位慢 span。

### IstioCircuitBreakerOverflow
DestinationRule `connectionPool` 上限被打满，Envoy 直接返回 503 UO（演示见 deploy/k8s/README.md 演示 5）。
确认是突发流量还是下游变慢；按容量调整 `http2MaxRequests` / `maxPendingRequests`。

### IstioOutlierEjection
异常检测把某些端点剔除（连续 5xx / 连接失败）。剔除到期后自动恢复；持续发生说明对应 Pod 有问题（演示 4）。

### IstiodDown
istiod 不可用：新 Pod 无法注入 sidecar，配置不再下发（已有流量不受影响）。`kubectl -n istio-system get pods`。

## kubernetes —— 工作负载（仅 K8S）

### KubeDeploymentReplicasUnavailable
可用副本少于期望：镜像拉取失败、探针失败、资源不足。`kubectl -n <ns> describe deploy/<name>`、`kubectl get events --sort-by=.lastTimestamp`。

### KubeDeploymentScaledToZero
Deployment 被缩容到 0（服务已停止）。确认是否计划内；恢复：`kubectl -n <ns> scale deploy/<name> --replicas=1`。

### PostgresBackupTooOld
每日 `postgres-backup` CronJob 超过 26 小时没有成功。`kubectl -n simple get cronjob,job -l app=postgres-backup`，
看最近 Job 的日志；常见原因：PVC 满（`kubectl -n simple exec` 进任一挂载 Pod 执行 `df -h /backups`）、密码变更、postgres 不可用。
手动补一次：`kubectl -n simple create job --from=cronjob/postgres-backup backup-now`。详见 [backup-restore.md](backup-restore.md)。

### KubeJobFailed
某个 Job 达到 backoffLimit 仍失败（迁移 Job `migrate`、备份、k6 等）。`kubectl -n <ns> logs job/<name> --all-containers`；
修复后删除失败的 Job（告警随之恢复），迁移 Job 删除后重新 apply。

### HpaMaxedOut
HPA 的当前副本数等于 `maxReplicas` 已持续 15 分钟：CPU 仍高于目标（80% request），自动扩容已经到顶。
`kubectl -n <ns> describe hpa <name>` 看当前利用率与事件；先确认是不是异常流量（APISIX 限流指标、GatewayIngress5xxRate），
再决定提高 `maxReplicas`（services/<name>/deploy/scaling.yaml、deploy/k8s/gateway/hpa.yaml、入口网关在 ingress.yaml 的 parametersRef）或加节点。

### HpaMetricsUnavailable
HPA 的 `ScalingActive` 条件为 False（典型原因：metrics-server 不可用、容器没有 CPU request、Pod 刚启动还没有指标）。
`kubectl top pods -n simple` 能否返回、`kubectl -n kube-system logs deploy/metrics-server`；HPA 在恢复前保持当前副本数不变。

### KubePodCrashLooping
10 分钟内重启 ≥ 3 次。`kubectl logs <pod> -c <container> --previous` 看崩溃前日志。

### KubeContainerOOMKilled
容器因超过内存 limit 被 OOMKilled。看 `container_memory_working_set_bytes` 趋势，确认是泄漏还是 limit 过小，再调整 `resources.limits.memory`。

### KubeContainerMemoryNearLimit
工作集内存达到 limit 的 90% 持续 5 分钟，即将 OOM。同上。

### KubePodNotReady
Pod 处于 Pending / Unknown / Failed 超过 5 分钟：调度失败（资源、PVC）、镜像问题。`kubectl describe pod`。

### KubePersistentVolumeFillingUp
PVC 剩余空间 < 10%。扩容 PVC（StorageClass 需 `allowVolumeExpansion`）或清理数据（Prometheus 缩短 retention、Loki/Tempo 保留期）。
注：kind 的 local-path 卷不提供 kubelet 卷统计，本地不会触发，逻辑由 `alerts.test.yml` 单测覆盖。

### KubePersistentVolumeClaimNotBound
PVC 未绑定：StorageClass 不存在或无可用 PV。`kubectl describe pvc`。

## ha

高可用（集群成员、主节点、故障切换）。

各集群的拓扑、切换机制与实测切换耗时见 [ha-failover.md](ha-failover.md) 与 [docs/middleware.md](../middleware.md)。

### PostgresNoPrimary
集群里没有主库：所有写请求失败（下单 503），读请求如走主库也失败。正常的自动切换会在 30s 内完成，此告警表示切换没有发生或失败。
compose：`docker compose exec pg-1 patronictl -c /etc/patroni/patroni.yml list` 看成员状态；etcd 是否有多数派
（`docker compose exec etcd-0 etcdctl endpoint health --cluster`）——etcd 失去多数派时 Patroni 会主动降级主库（防脑裂）。
K8S：`kubectl -n simple get cluster postgres -o wide`、`kubectl -n cnpg-system logs deploy/cnpg-controller-manager`。
必要时手动提升：compose `patronictl failover --candidate pg-N --force`，K8S `kubectl cnpg promote postgres postgres-N`。

### PostgresRwEndpointMissing
读写入口后面没有主库：compose 是 HAProxy `postgres-rw` 后端没有通过 `/primary` 检查的节点（http://localhost:8404/stats），
K8S 是 Service `postgres-rw` 没有就绪端点（`kubectl -n simple get endpointslices -l kubernetes.io/service-name=postgres-rw`）。
通常与 PostgresNoPrimary 同时出现；如果只有它触发，检查 HAProxy 到各节点 8008 端口的连通性 / Patroni REST 鉴权。

### PostgresReplicasMissing
流复制的副本少于 2 个：还能承受的故障数减少。看哪个节点不在 streaming：`patronictl list` / `kubectl cnpg status postgres`。
副本重建：compose `patronictl reinit simple-pg pg-N`；K8S 删除该实例的 PVC 与 Pod，CNPG 会重新克隆。

### PostgresNoSyncStandby
没有同步副本（两个副本都掉线或都落后）。我们用的是非严格同步（compose `synchronous_mode_strict: false`，
K8S `dataDurability: preferred`）：此时主库继续接受写入但退化为异步，主库再宕机可能丢失最近提交的事务。尽快恢复副本。

### PostgresFailoverOccurred
过去 15 分钟内发生过主库切换（timeline 增加）。确认是计划内（演练 / 升级）还是故障：`patronictl history`、
`kubectl -n simple describe cluster postgres`（Events）。检查切换窗口内的失败请求与 outbox / 消费者是否一致（[ha-failover.md](ha-failover.md#对账方法)）。

### RabbitMQNodeMissing
集群在线节点少于 3：quorum 队列（3 副本）仍可用但已不能再承受节点故障。
`docker compose exec rabbitmq-0 rabbitmqctl cluster_status` / `kubectl -n simple exec rabbitmq-server-0 -- rabbitmqctl cluster_status`；
重启的节点会自动重新加入；`rabbitmq-queues check_if_node_is_quorum_critical` 可判断某节点能否安全下线。

### KafkaBrokerMissing
Kafka 在线 broker 少于 3：RF=3、min.insync=2 的主题仍可读写，再坏一个就写不进去。compose `docker compose ps kafka-1 kafka-2 kafka-3`，
K8S `kubectl -n kafka get pods -l strimzi.io/cluster=simple`。

### KafkaPartitionBelowMinISR
分区 ISR 少于 min.insync.replicas（2）：acks=all 的写入返回 NOT_ENOUGH_REPLICAS，order 的 Kafka relay 把事件留在 outbox
（`kafka_published_at IS NULL`）稍后重试，不丢数据；恢复 broker 后自动追平。见 [OutboxKafkaBacklog](#outboxkafkabacklog)。

### RedisNodeMissing
Redis Cluster 在线节点少于 6。单个节点宕机：若是主节点，其副本在 cluster-node-timeout（5s）后被提升，期间该分片的键请求失败，
order / bff 自动降级为直接查数据库（`order_idempotency_cache_total{result="error"|"bypass"}`、`bff_cache_total`）。
节点恢复后以副本身份重新加入。`redis-cli -a … cluster nodes` 查看。

### RedisClusterStateFail
集群状态 fail：存在没有可用主节点的槽位（同一分片的主和从都宕机，或多数主节点失联）。应用已降级（缓存 / 幂等快速路径失效，
K8S APISIX 限流 `allow_degradation: true` 放行），业务不失败但数据库负载上升。恢复节点；如节点数据丢失需
`redis-cli --cluster fix` 重新分配槽位（https://redis.io/docs/latest/operate/oss_and_stack/management/scaling/ ）。

### RedisReplicasMissing
副本少于 3：某个主分片没有副本，它再宕机就会进入 RedisClusterStateFail。被提升的旧副本重新加入后会成为副本，通常自愈。

### RedisMemoryHigh
节点内存 > maxmemory 的 90%：`volatile-lru` 开始淘汰带 TTL 的键（缓存命中率下降，不影响正确性）。确认没有不带 TTL 的大键
（`redis-cli --bigkeys`），必要时调大 maxmemory / 容器内存。

## observability —— 监控自身

### PrometheusRuleEvaluationFailures
规则评估失败（告警可能失效）。Prometheus `/rules` 页面看 lastError；用 `scripts/ci/check-alerts.sh` 本地复现。

### AlertmanagerNotificationsFailing
Alertmanager 发送通知失败：接收端（alert-sink / 真实渠道）不可达。`kubectl -n monitoring logs prometheus-alertmanager-0`。

### OtelCollectorExportFailures
Collector 导出器持续失败（Tempo / Loki 不可用）。`kubectl -n observability logs ds/otel-collector`。

### OtelCollectorQueueNearFull
Collector 发送队列 > 80%，满后新数据被丢弃；通常因后端变慢。

### TelemetryBackendDown
Tempo 或 Loki 不可用：链路 / 日志查询失效，但不影响业务。检查对应 Pod / 容器与 PVC。

---

## 演练记录

`e2e/drills/alerts-drill.sh` 注入三类故障，并在 alert-sink 收到的通知中按 `startsAt ≥ 注入时刻` 匹配 firing、
按同一指纹（fingerprint + startsAt）匹配 resolved，两者都收到才算通过（任一超时脚本退出非 0）。
“收到用时”从注入（或恢复）动作完成算起，包含 `for:` 等待、抓取 / 评估间隔（15s）与 Alertmanager `group_wait`（10s）/ `group_interval`（30s）。

| 场景 | 注入方式 | compose（2026-11-26 01:26–01:31 UTC） | K8S kind（2026-11-26 01:11–01:17 UTC） |
| --- | --- | --- | --- |
| 服务宕机 | compose：`stop risk`；K8S：`scale deploy/risk --replicas=0` | `ServiceDown{service=risk}` firing 75s 后收到 → 恢复后 resolved 30s 收到 | `KubeDeploymentScaledToZero{deployment=risk}` firing 94s 后收到 → resolved 24s 收到 |
| 死信 | 向 `simple.events` 发布路由键 `order.created`、内容非法 JSON 的毒消息，约 5 次投递后进 DLQ | `DeadLetterQueueNotEmpty`（inventory / notification 两个 DLQ 各 1 条）firing 30s → 清空 DLQ 后 resolved 31s | 同左，firing 34s → resolved 27s |
| 消费积压 | 停 analytics，k6 以 20 rps 下单 10s | `KafkaConsumerLagHigh{consumergroup=analytics}`（lag 201）firing 70s → 恢复 analytics 后 resolved 28s | 同左（lag 146），firing 72s → resolved 24s |

原始输出（compose，节选）：

```text
[+  96s] 收到 ServiceDown firing（等待 75s）
     firing   ServiceDown {'service': 'risk', 'severity': 'critical'} startsAt=2026-11-26T01:27:30.042Z
[+ 127s] 收到 ServiceDown resolved（等待 30s）
     resolved ServiceDown {'service': 'risk', 'severity': 'critical'} startsAt=2026-11-26T01:27:30.042Z endsAt=2026-11-26T01:27:45.042Z
[+ 157s] 收到 DeadLetterQueueNotEmpty firing（等待 30s）
     DLQ：inventory.order-events.dlq 1 notification.order-events.dlq 1
[+ 188s] 收到 DeadLetterQueueNotEmpty resolved（等待 31s）
[+ 272s] 收到 KafkaConsumerLagHigh firing（等待 70s）
     summary: 消费组 analytics 在 simple.order-events 上落后 201 条
[+ 302s] 收到 KafkaConsumerLagHigh resolved（等待 28s）
ALERTS DRILL OK (compose: down dlq lag)
```

K8S 中停 analytics 时 `KubeDeploymentScaledToZero{deployment=analytics}` 也同时 firing / resolved，符合预期。
`KubePersistentVolumeFillingUp` 无法在 kind 上实测（local-path 卷没有 `kubelet_volume_stats_*`），只由 promtool 单元测试覆盖。
