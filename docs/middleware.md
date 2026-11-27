# 中间件完善度清单

逐项核对每个中间件在 compose 与 K8S（kind）中的指标、健康检查、资源限制、高可用（PDB / 反亲和）、持久化、看板、告警与备份，以及数据层集群方案与选择理由。
compose 与 K8S（kind，1 控制面 + 3 worker）列均为 2026-11-26（Asia/Shanghai）在本仓库环境中实际核对的结果。

图例：✅ 已具备并验证 · ➖ 不适用 / 有意不做（见备注） · ⚠️ 已知缺口

## 集群方案与理由

### PostgreSQL

- **compose**：Patroni 4.1.5 + etcd 3 节点（pg-0/1/2）。同步复制 `synchronous_mode: true`、`synchronous_mode_strict: false`（非严格）：存在同步副本时提交等待 1 个同步备库确认，故障转移只提升同步副本，已提交事务 RPO=0；没有健康副本时自动退回异步，保证可写。入口是 HAProxy：`postgres:5432` 经 Patroni `/primary` 探活打到当前主库，`5433` 经 `/replica` 打到副本。
  选 Patroni 而不是“一主两从 + 自己写切换脚本”，是因为要有自动选主、配置的同步复制与现成的 REST 探活，HAProxy 才能在主库切换后把连接切走（`on-marked-down shutdown-sessions`）。
- **K8S**：CloudNativePG 1.30.2，Cluster `postgres`，3 实例，同样“任意 1 个同步副本、`dataDurability: preferred`”（对应非严格同步）。应用连 `postgres-rw`（读写）/ `postgres-ro`（recommendation 的只读查询）。
  选 CNPG 而不是自建 StatefulSet + Patroni，是因为官方 Operator 负责选主、服务端点、PDB、滚动更新与指标，避免在 kind 里再运一套 etcd。例外：CNPG 1.30.2 官方支持矩阵是 PG 15–18，本仓库继续用 PG 19 镜像（见 [VERSIONS.md](VERSIONS.md)）。2026-11-26 已在 kind 上实测：初始化、3 实例流复制（`sync_state=quorum`）、故障切换（19.8s）均成功。

- **查询观测**：compose 与 K8S 均常驻开启 `pg_stat_statements`（`track=all`）与 `auto_explain`（200ms、10% 采样，带 ANALYZE/BUFFERS），以及 `track_io_timing`。2026-11-26 用它做了一轮“没走索引 / 有损耗查询”排查，问题、修复与前后对比见 [db-performance.md](db-performance.md)。

### Redis

6 节点 Redis Cluster（3 主 3 从），不用 Sentinel。理由：本仓库的用量是缓存与幂等键，需要分片余量；order（go-redis ClusterClient）、bff（ioredis Cluster）、APISIX `limit-count`（`policy: redis-cluster`）都原生支持 Cluster；Sentinel 只做主从故障转移、不能分片。`cluster-node-timeout 5000`，K8S 用拓扑约束尽量让每个主与其从不在同一 worker。

真实用途与降级：

| 调用方 | 用途 | Redis 不可用时 |
| --- | --- | --- |
| order | `Idempotency-Key` 快速路径（命中则不再查库） | 回落到数据库唯一约束；2s 冷却熔断，短超时 |
| bff | 商品目录 read-through 缓存（TTL 5s） | 直接读数据库；`enableOfflineQueue=false`、命令超时 200ms、2s 熔断 |
| APISIX（仅 K8S） | `limit-count` 跨副本共享计数 | `allow_degradation: true`，计数存储故障时放行请求 |

选 Cluster 还要求节点重启后能重新找到对等节点：compose / K8S 共用 `deploy/compose/redis/redis-start.sh`，起来后按主机名 `CLUSTER MEET`，避免容器换 IP 后出现 `noaddr`、故障转移选不出副本（见 [ha-failover.md](runbooks/ha-failover.md)）。

### RabbitMQ

3 节点集群，业务队列为 quorum queue（Raft，3 副本，含 DLQ 与延迟重试拓扑，见 `rabbitmq.conf` / `definitions.json`）。`cluster_partition_handling = pause_minority`，避免脑裂后两边都接受写入。compose 用 classic_config 静态发现 + HAProxy 的 `rabbitmq:5672` / `15672`（leastconn）；K8S 用 RabbitMQ Cluster Operator 2.23.3，Service 仍叫 `rabbitmq`，应用 DSN 不用改。选 Operator 而不是自建 StatefulSet，是因为官方负责对等发现、对等密匙、成员变更与对等重建。

### Kafka

3 broker（compose 为 KRaft 混合角色 kafka-1/2/3；K8S 为 Strimzi 1.3.1 的 3 个 dual-role 节点），主题 `simple.order-events` RF=3、`min.insync.replicas=2`，`unclean.leader.election.enable=false`。单 broker 故障时 ISR 仍满足 2，生产者（acks=all）不丢已确认消息；允许短暂不可用也不做脏选主。

### 客户端重连

应用不直连某个固定的主库 / 主节点主机名：compose 一律走 HAProxy 别名（`postgres`、`rabbitmq`）或 Redis Cluster / Kafka 多种子地址；K8S 走 `postgres-rw`、`rabbitmq`、`redis-0..2.redis-headless`、`simple-kafka-kafka-bootstrap`。主切换后，HAProxy / Service 端点更新，客户端连接失败即重试（pgxpool、pg Pool、libpq 已有超时与重连，见下文「自愈」）。

## K8S（kind）

| 组件 | 指标（抓取方式） | 存活 / 就绪探针 | 内存上限 | PDB | 持久化 | 看板 | 告警组 | 备份 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PostgreSQL 19 ×3（CloudNativePG） | ✅ CNPG :9187 + 自定义 `simple_replication`；postgres_exporter 指向 `postgres-rw` | ✅ Operator 管理 | 1Gi（request 384Mi） | ✅ CNPG `enablePDB` | ✅ PVC 5Gi ×3 | ✅ 高可用 | `postgres`、`ha` | ✅ 每日 CronJob，连 `postgres-rw` |
| RabbitMQ 4.4 ×3（Cluster Operator） | ✅ 内置 :15692 | ✅ Operator 管理 | 768Mi（request 384Mi） | ✅ `maxUnavailable: 1` | ✅ PVC | ✅ 高可用 / 中间件 | `messaging`、`ha` | ⚠️ 定义随 ConfigMap 下发，可重建 |
| Kafka 4.3.2 ×3（Strimzi KRaft） | ✅ Strimzi Metrics Reporter :9404 + Kafka Exporter | ✅ Strimzi | 1Gi（request 640Mi，heap 256–512m） | ✅ Strimzi 自动 | ✅ PVC | ✅ 中间件 / 高可用 | `kafka`、`kafka-broker`、`ha` | ➖ 旁路数据，可由 outbox 回放重建（docs/kafka.md） |
| Redis 8.12 ×6（StatefulSet） | ✅ 每 Pod redis_exporter :9121 | ✅ | 128Mi（request 48Mi）+ exporter 64Mi | ✅ `maxUnavailable: 1` | ✅ PVC 256Mi ×6 | ✅ 高可用 | `ha` | ➖ 缓存；幂等键有 DB 唯一约束兜底 |
| CloudNativePG Operator | ✅ 控制器已部署（cnpg-system） | ✅ | 见官方清单 | ➖ | ➖ | — | — | ➖ |
| RabbitMQ Cluster Operator | ✅ | ✅ | 见官方清单 | ➖ | ➖ | — | — | ➖ |
| cert-manager 1.21.3 | ✅（Operator 2.20+ 用来签 webhook 证书） | ✅ | 见官方清单 | ➖ | ➖ | — | — | ➖ |
| Strimzi Cluster Operator | ✅ :8080/metrics | ✅ / ✅ | 384Mi | ➖ | ➖ | — | `kafka-broker`（调和失败、证书将过期） | ➖ |
| APISIX 3.21（standalone，2 副本） | ✅ prometheus 插件 :9091 | ✅ / ✅ | 512Mi | ✅ `minAvailable: 1` | ➖ 无状态（路由在 ConfigMap） | ✅ 中间件 | `gateway` | ➖ |
| Gateway API 入口网关 `simple-ingress-istio`（Istio 自动部署的 Envoy，2 副本） | ✅ :15020（Istio 指标合并） | ✅ `/healthz/ready` | 512Mi | ✅ `minAvailable: 1` | ➖ 无状态 | ✅ 中间件（入口行） | `gateway`（`IngressGatewayDown`、`IngressGateway5xxRate`） | ➖ |
| Istio 1.32 istiod | ✅ :15014 | ➖ 上游只有 readiness / ✅ | 1Gi | ➖ istioctl 默认 | ➖ | ✅ 中间件（网格 5xx、熔断） | `istio` | ➖ |
| Prometheus 3.16 | ✅ 自抓 | ✅ / ✅ | 1Gi（reloader 64Mi） | ➖ | ✅ PVC | ✅ | `observability` | ➖ 指标可丢 |
| Alertmanager 0.35.1 | ✅ :9093（Pod 注解） | ✅ / ✅ | 128Mi（reloader 64Mi） | ➖ | ✅ PVC 256Mi | ✅ Grafana 数据源 | `observability`（通知失败） | ➖ |
| kube-state-metrics 2.20 | ✅ | ✅ / ✅ | 256Mi | ➖ | ➖ | — | `kubernetes` 的数据来源 | ➖ |
| Grafana 13.3 | ✅ /metrics（Pod 注解；compose 在 `telemetry` 任务） | ✅ `/api/health` / ✅ | 512Mi | ➖ | ✅ PVC | — | `services`（目标宕机） | ➖ 看板在 Git |
| Tempo 3.1 / Loki 3.7 | ✅ /metrics | ✅ / ✅ | 1Gi / 1Gi | ➖ | ✅ PVC | ✅ 数据源 | `observability` | ➖ |
| OTel Collector 0.166（DaemonSet） | ✅ :8888 | ✅ :13133 / ✅ | 512Mi | ➖ | ➖ | ✅ 总览 | `observability`（导出失败、队列将满） | ➖ |
| pricing（应用，2 副本） | ✅ | ✅ / ✅ | 512Mi | ✅ `minAvailable: 1` | ➖ | ✅ 总览 | `services` | ➖ |

数据层中间件不注入 Istio sidecar（`sidecar.istio.io/inject: "false"`）。命名空间 `simple` 是 STRICT mTLS，网格内客户端走 auto-mTLS 访问无 sidecar 的端点时发明文，无需再为它们写 DestinationRule。

反亲和：PG / RabbitMQ / Kafka 使用 `requiredDuringSchedulingIgnoredDuringExecution`，3 个实例分到 3 个 worker；Redis 6 Pod 用 `topologySpreadConstraints`（`nodeTaintsPolicy: Honor`，不把控制面算作一个拓扑域）目标为每 worker 2 个。kind 配置见 `deploy/k8s/kind/cluster.yaml`。节点故障演练用删除 Pod 模拟，不停整个 kind 节点（所有节点共享宿主机 CPU / 内存）。

## compose

| 组件 | 健康检查 | `mem_limit` | `restart` | 数据卷 |
| --- | --- | --- | --- | --- |
| etcd-0/1/2 | ✅ | 见 compose.yaml | unless-stopped | `etcd-N-data` |
| pg-0/1/2（Patroni）/ postgres-exporter / HAProxy | ✅ / ✅ / ✅ | 见 compose.yaml（PG 与 HAProxy） | unless-stopped | `pg-N-data` |
| rabbitmq-0/1/2 | ✅ | 512m | unless-stopped | `rabbitmq-N-data` |
| kafka-1/2/3 / kafka-exporter | ✅ / ✅ | 768m（heap 256–384m）/ 128m | unless-stopped | `kafka-N-data` |
| redis-0..5 / redis-exporter（obs） | ✅ / ✅ | Redis `maxmemory 64mb`；容器限制见 compose.yaml | unless-stopped | `redis-N-data` |
| prometheus / alertmanager / alert-sink | ✅ / ✅ / ✅ | 1g / 128m / 128m | unless-stopped | `promdata` / `alertmanagerdata` |
| grafana | ✅ | 512m | unless-stopped | `grafanadata` |
| loki / tempo / otel-collector | ⚠️ 无（distroless 镜像没有 shell / curl，无法写 `healthcheck`；由 Prometheus 抓取失败告警 `ServiceDown` 兜底） | 1g / 1g / 512m | unless-stopped | `lokidata` / `tempodata` |

宿主机入口（均经 HAProxy，绑定 127.0.0.1）：`5432` 主库、`5433` 只读、`5672` AMQP、`15672` 管理界面、`8404` HAProxy `/stats` 与 `/metrics`。Kafka 外部端口 `29092` / `29093` / `29094`。Redis 不映射到宿主机。

运维探活不要写死 `postgres` / `rabbitmq` / `kafka` 容器名，用 `scripts/lib/compose-ha.sh`（`pg_leader`、`pg_exec`、`rmq_exec`、`kafka_exec`、`redis_cli`）。备份：`scripts/pg-backup.sh backup|restore-check`，见 [runbooks/backup-restore.md](runbooks/backup-restore.md)。故障演练：`python3 scripts/ha-drill.py compose all`，代表值见 [runbooks/ha-failover.md](runbooks/ha-failover.md)。

看板「simple 高可用集群」（uid `simple-ha`）同时用于 compose 与 K8S。

## 资源

box：8 CPU、15 GB 内存、无 swap。compose 与 kind **不要同时运行**。

compose 侧已按实测下调：RabbitMQ 每节点 512m，Kafka 每节点 768m（heap 256–384m），Redis `maxmemory 64mb`。不要在同一台机器上再拉起 kind。

K8S 侧实际采用的 request（2026-11-26 部署时未再下调，3 worker + 全部工作负载跑起来后 box 仍剩约 5.9 GiB available，演练期间也没有 Pending）：CNPG 每实例 384Mi、RabbitMQ 384Mi、Kafka 640Mi、Redis 每 Pod 48Mi + exporter 16Mi，外加 Operator / Istio / Prometheus / 应用 / cert-manager。3 个 worker 共享同一台宿主机的 15 GB。

## 依赖重启 / 重建后的自愈（本轮回归中发现并修复）

| 现象（修复前，实测） | 原因 | 修复 | 修复后验证（2026-11-26 UTC） |
| --- | --- | --- | --- |
| PostgreSQL 重启后第一次支付回调返回 503，K8S GraphQL smoke 失败一次 | payment-adapter 每线程长连接已被对端关闭，`PQstatus` 要到下一次使用失败才变为 `CONNECTION_BAD` | 连接丢失时重连并重试一次（`record_payment` 按渠道流水号幂等） | compose 重启当时的库容器后 `scripts/smoke.sh` 一次通过（01:44:47）；K8S 删除当时的 `postgres-0` 后 smoke-graphql 一次通过（01:45:58）。集群化之后的切换数字见 [ha-failover.md](runbooks/ha-failover.md) |
| 同上，payment outbox 1 条事件一直 pending，订单停在 created | relay 线程阻塞在 `PQconnectdb`：数据库容器换 IP，libpq 默认无连接超时 | `pg_connect()`：`connect_timeout=5` + TCP keepalive（`PQconnectdbParams`） | 同上，支付事件正常投递、订单 paid |
| 推荐接口在 PostgreSQL 重启后返回 500（每条池连接失败一次） | recommendation 连接池同样问题 | 连接超时 / keepalive + 失败时 `PQreset` 并重试一次只读查询；新指标 `recommendation_pg_reconnects_total` | 重启后 5 次请求全部 200，重连计数 1 |
| compose 中 bff 重建后前端 `/graphql` 持续 502 | nginx 只在启动时解析 `bff` 一次，仍连旧 IP | upstream `server … resolve` + `resolver`（来自容器 resolv.conf；K8S 用全限定名） | 强制重建 bff 后浏览器 e2e 通过（compose 与 K8S） |
| PG 主库故障转移时 BFF 进程退出；偶发写入 404 | Pool 未处理 `'error'`；order 未检查 `rows.Err()` | 见 [ha-failover.md 过程中修复](runbooks/ha-failover.md#过程中修复) | 此后读路径 0 失败，写入失败均为 503 |
| Redis 主节点被杀后副本未提升（`noaddr`） | 节点重建换 IP，集群总线仍记旧地址 | `redis-start.sh` 启动时 `CLUSTER MEET` | compose 再演练 7.3s 完成切换，0 失败 |

Go（pgxpool 定期健康检查）、Node（pg Pool 丢弃出错连接）与 Python 服务在同样的重启下无需改动，smoke 全部通过。

## 已知缺口（有意保留或受环境限制）

- **APISIX 与入口网关**只存在于 K8S（compose 没有网关）。两者都是 2 副本 + PDB，限流计数 `limit-count` 走 Redis Cluster；`limit-req` / `limit-conn` 是每个副本各自的内存计数。入口网关没有配 HPA，监听器只有明文 HTTP。
- **PVC 容量告警**：kind 的 local-path 卷不提供 `kubelet_volume_stats_*`，`KubePersistentVolumeFillingUp` 只经 promtool 单元测试验证，无法在本集群实测。
- **备份**：只做了逻辑备份，与数据库在同一存储；未做 WAL 归档 / 时间点恢复与异地副本。compose 备份经当前 Patroni 主库；K8S 经 `postgres-rw`。
- **compose 中 loki / tempo / otel-collector** 无容器级健康检查（见上）。
- **cert-manager** 仅为满足 RabbitMQ Cluster Operator 2.20+ 的 webhook 证书要求而安装，本仓库没有其它 Certificate。

告警规则与处置：[runbooks/alerts.md](runbooks/alerts.md)；故障演练：[runbooks/ha-failover.md](runbooks/ha-failover.md)；版本来源：[VERSIONS.md](VERSIONS.md)。
