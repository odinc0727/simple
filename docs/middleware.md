# 中间件完善度清单

逐项核对每个中间件在 compose 与 K8S（kind）中的指标、健康检查、资源限制、高可用（PDB）、持久化、看板、告警与备份。
表中内容均为 2026-11-26（UTC）在本仓库环境中实际核对的结果（`docker compose config`、`kubectl get … -o json`、Prometheus 目标与查询）。

图例：✅ 已具备并验证 · ➖ 不适用 / 有意不做（见备注） · ⚠️ 已知缺口

## K8S（kind）

| 组件 | 指标（抓取方式） | 存活 / 就绪探针 | 内存上限 | PDB | 持久化 | 看板 | 告警组 | 备份 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PostgreSQL 19（StatefulSet） | ✅ postgres_exporter v0.21.1（最小权限角色 `postgres_exporter` / `pg_monitor`） | ✅ / ✅ `pg_isready` | 2Gi | ➖ 单实例 | ✅ PVC | ✅ 中间件 | `postgres` | ✅ 每日 CronJob + 恢复演练 |
| RabbitMQ 4.4（StatefulSet） | ✅ 内置 `rabbitmq_prometheus` :15692 | ✅ / ✅ | 1Gi | ➖ 单实例 | ✅ PVC | ✅ 中间件 | `messaging` | ⚠️ 未备份定义（定义在 `definitions.json` 中随部署下发，可重建） |
| Kafka 4.3.2（Strimzi KRaft） | ✅ Strimzi Metrics Reporter :9404 + Kafka Exporter（lag） | ✅ / ✅（Strimzi 管理） | 1536Mi | ✅ Strimzi 自动创建 | ✅ PVC 5Gi | ✅ 中间件 | `kafka`、`kafka-broker` | ➖ 旁路数据，可由 outbox 回放重建（docs/kafka.md） |
| Strimzi Cluster Operator | ✅ :8080/metrics（Pod 注解） | ✅ / ✅ | 384Mi | ➖ | ➖ | — | `kafka-broker`（调和失败、证书将过期） | ➖ |
| APISIX 3.21（standalone） | ✅ prometheus 插件 :9091 | ✅ / ✅ | 512Mi | ➖ 单副本（演示） | ➖ 无状态（路由在 ConfigMap） | ✅ 中间件 | `gateway` | ➖ |
| Istio 1.32 istiod | ✅ :15014 | ➖ 上游只有 readiness / ✅ | 1Gi | ➖ istioctl 默认 | ➖ | ✅ 中间件（网格 5xx、熔断） | `istio` | ➖ |
| Prometheus 3.16 | ✅ 自抓 | ✅ / ✅ | 1Gi（reloader 64Mi） | ➖ | ✅ PVC | ✅ | `observability` | ➖ 指标可丢 |
| Alertmanager 0.35.1 | ✅ :9093（Pod 注解） | ✅ / ✅ | 128Mi（reloader 64Mi） | ➖ | ✅ PVC 256Mi（静默 / nflog） | ✅ Grafana 数据源 | `observability`（通知失败） | ➖ |
| kube-state-metrics 2.20 | ✅ | ✅ / ✅ | 256Mi | ➖ | ➖ | — | `kubernetes` 的数据来源 | ➖ |
| Grafana 13.3 | ✅ /metrics（Pod 注解；compose 在 `telemetry` 任务） | ✅ `/api/health` / ✅ | 512Mi | ➖ | ✅ PVC | — | `services`（目标宕机） | ➖ 看板在 Git |
| Tempo 3.1 / Loki 3.7 | ✅ /metrics | ✅ / ✅ | 1Gi / 1Gi | ➖ | ✅ PVC | ✅ 数据源 | `observability` | ➖ |
| OTel Collector 0.166（DaemonSet） | ✅ :8888 | ✅ :13133 / ✅ | 512Mi | ➖ | ➖ | ✅ 总览 | `observability`（导出失败、队列将满） | ➖ |
| pricing（应用，2 副本） | ✅ | ✅ / ✅ | 512Mi | ✅ `minAvailable: 1` | ➖ | ✅ 总览 | `services` | ➖ |

## compose

| 组件 | 健康检查 | `mem_limit` | `restart` | 数据卷 |
| --- | --- | --- | --- | --- |
| postgres / postgres-exporter | ✅ / ✅ | 2g / 128m | unless-stopped | `pgdata` |
| rabbitmq | ✅ | 1g | unless-stopped | `rabbitdata` |
| kafka / kafka-exporter | ✅ / ✅ | 1536m / 128m | unless-stopped | `kafkadata` |
| prometheus / alertmanager / alert-sink | ✅ / ✅ / ✅ | 1g / 128m / 128m | unless-stopped | `promdata` / `alertmanagerdata` |
| grafana | ✅ | 512m | unless-stopped | `grafanadata` |
| loki / tempo / otel-collector | ⚠️ 无（distroless 镜像没有 shell / curl，无法写 `healthcheck`；由 Prometheus 抓取失败告警 `ServiceDown` 兜底） | 1g / 1g / 512m | unless-stopped | `lokidata` / `tempodata` |

PostgreSQL 备份：`scripts/pg-backup.sh backup|restore-check`，见 [runbooks/backup-restore.md](runbooks/backup-restore.md)。

## 依赖重启 / 重建后的自愈（本轮回归中发现并修复）

| 现象（修复前，实测） | 原因 | 修复 | 修复后验证（2026-11-26 UTC） |
| --- | --- | --- | --- |
| PostgreSQL 重启后第一次支付回调返回 503，K8S GraphQL smoke 失败一次 | payment-adapter 每线程长连接已被对端关闭，`PQstatus` 要到下一次使用失败才变为 `CONNECTION_BAD` | 连接丢失时重连并重试一次（`record_payment` 按渠道流水号幂等） | compose `restart postgres` 后 `scripts/smoke.sh` 一次通过（01:44:47）；K8S 删除 `postgres-0` 后 smoke-graphql 一次通过（01:45:58） |
| 同上，payment outbox 1 条事件一直 pending，订单停在 created | relay 线程阻塞在 `PQconnectdb`：数据库容器换 IP，libpq 默认无连接超时 | `pg_connect()`：`connect_timeout=5` + TCP keepalive（`PQconnectdbParams`） | 同上，支付事件正常投递、订单 paid |
| 推荐接口在 PostgreSQL 重启后返回 500（每条池连接失败一次） | recommendation 连接池同样问题 | 连接超时 / keepalive + 失败时 `PQreset` 并重试一次只读查询；新指标 `recommendation_pg_reconnects_total` | 重启后 5 次请求全部 200，重连计数 1 |
| compose 中 bff 重建后前端 `/graphql` 持续 502 | nginx 只在启动时解析 `bff` 一次，仍连旧 IP | upstream `server … resolve` + `resolver`（来自容器 resolv.conf；K8S 用全限定名） | 强制重建 bff 后浏览器 e2e 通过（compose 与 K8S） |

Go（pgxpool 定期健康检查）、Node（pg Pool 丢弃出错连接）与 Python 服务在同样的重启下无需改动，smoke 全部通过。

## 已知缺口（有意保留或受环境限制）

- **单实例**：PostgreSQL、RabbitMQ、Kafka、APISIX 在演示环境都是单副本，PDB 对它们没有意义（`minAvailable: 1` 会阻塞节点排空）。
  生产建议：CloudNativePG 多实例、RabbitMQ 3 节点 quorum 队列、Kafka 3 broker（`min.insync.replicas=2`）、APISIX ≥2 副本 + PDB。
- **PVC 容量告警**：kind 的 local-path 卷不提供 `kubelet_volume_stats_*`，`KubePersistentVolumeFillingUp` 只经 promtool 单元测试验证，无法在本集群实测。
- **备份**：只做了逻辑备份，与数据库在同一存储；未做 WAL 归档 / 时间点恢复与异地副本。
- **compose 中 loki / tempo / otel-collector** 无容器级健康检查（见上）。

告警规则与处置：[runbooks/alerts.md](runbooks/alerts.md)；版本来源：[VERSIONS.md](VERSIONS.md)。
