# 高可用故障演练

在持续 k6 负载下硬杀（SIGKILL / 强制删除 Pod）各数据层集群的一个关键节点，测量组件切换耗时、失败请求数、消息丢失与重复。
命令与数字均在本仓库环境中实际跑过（时间均为 **Asia/Shanghai / UTC+8**）。脚本不会改生产数据之外的东西，但会短暂中断写入路径，只在演练环境运行。

## 怎么跑

```bash
# compose（当前栈必须已经是健康的集群拓扑，含 obs profile，以便抓取重复投递指标）
python3 e2e/drills/ha-drill.py compose all          # 依次 pg / redis / rabbitmq / kafka，每项约 3 分钟
python3 e2e/drills/ha-drill.py compose redis        # 只演练一项

# K8S（kind 集群 simple 就绪后；与 compose 不要同时跑，本机内存不够）
python3 e2e/drills/ha-drill.py k8s all
```

参数：`--rate 20`（默认，每秒请求数）、`--duration 120`、`--kill-at 30`（负载开始后多少秒杀节点）、`--restore-after 45`。
实现：`e2e/drills/ha-drill.py`（流程与对账）、`e2e/drills/ha_drill_k8s.py`（K8S 环境）、`e2e/loadtest/ha-drill.js`（80% `POST /v1/orders`，20% BFF 商品查询；每笔订单带唯一 `Idempotency-Key: drill-<run>-n`，请求超时 5s）。

原始 JSON 与逐请求记录写到 `diagnostics/out/ha-drill-<env>-<run>/`（不提交）；每次结束还会把表格追加到 `diagnostics/out/ha-drill-<env>.md`。整理后的代表值记在下面。

## 对账方法

演练脚本在 k6 结束后等待 outbox / 各 inbox 排空（最多约 3 分钟），然后按下面规则对账。手工复核时用同一套 SQL / 指标即可。

1. **失败请求**：k6 `--out json` 里 `http_reqs` 点的 `expected_response`。写路径预期 201（或被幂等回放的 200，本脚本每次用新 Key，所以成功即 201）；读路径预期 200。其它状态（含超时的 `0`）计为失败，并记录相对杀节点时刻的首个 / 最后一个失败。
2. **订单数**：`order_svc.orders` 中 `idempotency_key LIKE 'drill-<run_id>-%'` 的行数，与 k6 收到的 201 次数比较。DB 多于 201 表示事务已提交但客户端没收到响应（幂等键已占用，重试会得到同一订单，不丢单也不应多出业务单）。
3. **丢失**：同一批订单对应的 `order.created` outbox 行中：
   - `status <> 'published'`：还没投递到 RabbitMQ；
   - `kafka_published_at IS NULL`：还没投递到 Kafka；
   - `inventory_svc.inbox` / `notification_svc.inbox` / `analytics_svc.inbox` 中按 `event_id` 找不到对应行。
   排空后这四项应为 0。非 0 即消息丢失或消费者尚未追上（可再等一轮）。
4. **重复投递**：各消费者指标 `inventory_events_consumed_total{result="duplicate"}`、`notification_events_consumed_total{result="duplicate"}`、`analytics_events_total{result="duplicate"}` 在演练前后的增量。这是 inbox 去重拦截的重复投递次数，业务效果不重复。compose 直查服务 `/metrics`；K8S 从 Prometheus（`localhost:19090`）汇总，读取前等待一个抓取周期。

对应 SQL 见 `e2e/drills/ha-drill.py` 中的 `reconcile_sql()`。

## compose 实测（2026-11-26，UTC+8，20 req/s，120s，第 30 秒杀节点）

环境：box 8 CPU / 15 GB，Patroni 3 节点 + etcd 3、Redis Cluster 6 节点、RabbitMQ 3、Kafka 3（RF=3，min.insync=2），HAProxy 入口。负载 80% 下单 + 20% 读商品。

下面是修完演练中发现的客户端缺陷、并修完 Redis `noaddr` 之后的代表值。更早的轮次（BFF 崩溃、假 404、Redis 未切换）记在「过程中修复」里，不当作能力基线。

| 组件 | 被杀节点 | 组件切换耗时 | 写成功+失败 / 读成功+失败 | 失败时间窗（相对杀节点） | 订单 DB / k6 201 | 未投递 RMQ/Kafka | inbox 缺失 inv/notif/analytics | 重复投递（已去重） |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PostgreSQL（Patroni，ttl=20 / loop_wait=5） | pg-0 → pg-1 | 19.8 s | 1620+296 / 478+0，失败全是 503 | +0.3s … +19.1s | 1620 / 1620 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Redis Cluster | redis-0（副本 redis-4 提升为主） | 7.3 s | 1921+0 / 480+0 | — | 1921 / 1921 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| RabbitMQ | rabbitmq-1（quorum leader 迁走） | 1.5 s | 1921+0 / 480+0 | — | 1921 / 1921 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Kafka | kafka-1（分区 leader 迁走） | 10.2 s | 1920+0 / 480+0 | — | 1920 / 1920 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 3 |

读法：

- **PostgreSQL**：写入路径在主库切换期间返回 503（order 把连接失败映射为不可用），HAProxy 把流量切到新主库后恢复。读路径（BFF 商品查询，失败时回落数据库）0 失败。订单数与 201 一致，outbox / inbox 无丢失、无重复，RPO=0（同步复制，故障转移只提升同步副本）。组件切换耗时与写入失败窗口几乎重合，主要是 Patroni 等会话锁过期并提升新主（日志里约 19s）再加上 HAProxy 健康检查（`inter 2s fall 2`，约 4s 上限）。把 ttl / loop_wait 从 20 / 5 收到 12 / 2 后再跑一次，切换 22.3s、失败写入 342，**并未缩短**，不以更短 RTO 作为承诺；镜像默认仍用 12 / 2 作为新集群的下限，生产按网络质量放宽。
- **Redis**：`cluster-node-timeout 5000` 后副本提升，业务 0 失败——幂等键快速路径与商品缓存都在 Redis 不可用时回落数据库（见 [middleware.md](../middleware.md)）。
- **RabbitMQ**：quorum 队列在约 1.5s 内选出新 leader，客户端经 HAProxy 重连，0 失败、0 丢失。
- **Kafka**：分区 leader 在约 10.2s 内迁到其它 broker（`unclean.leader.election.enable=false`，ISR 至少 2）。订单与消息 0 丢失；analytics 消费者在 rebalance 时出现 3 次重复投递，均被 inbox 去重，业务不重复。

### 过程中修复

| 现象 | 原因 | 修复 | 修复后 |
| --- | --- | --- | --- |
| 第一次 PG 演练：BFF 读路径 278 次失败（状态 `0`），进程退出 | `pg` Pool 在主库断开时发出未处理的 `'error'` 事件，Node 默认把未处理 `error` 当作崩溃 | `services/bff/src/db.ts` 注册 `pool.on('error')`，丢弃坏连接并打日志 | 此后读路径 0 失败（11:28 轮 359+0，11:39 轮 478+0） |
| 第二次 PG 演练：1 次写入返回莫名 404 | 扫价格的 `Query` 在主库被杀时连接中断，代码没检查 `rows.Err()`，把空结果当成“商品不存在” | `services/order/service.go` 在扫完行后检查 `rows.Err()`，连接断开返回 503 | 11:39 轮失败全部是 503，不再出现 404 |
| 第一次 Redis 演练：70s 内副本未提升（`switchover_s=None`），`cluster nodes` 出现 `noaddr` | 此前整组 Redis 被 compose 重建，IP 变了，总线仍记着旧地址，故障转移选不出副本 | `deploy/compose/redis/redis-start.sh`（K8S 共用）：进程起来后按主机名对对等节点做 `CLUSTER MEET` | 11:44 轮 7.3s 完成切换，cluster_state=ok，redis-0 回来后以副本身份加入 redis-4 |

同一次「全部组件」跑（11:30–11:39）里的 Redis 行（`switchover_s=None`）作废，以 11:44 轮为准。

### K8S 部署与演练中修复

| 现象 | 原因 | 修复 | 修复后 |
| --- | --- | --- | --- |
| RabbitMQ Cluster Operator 清单 apply 失败 / Pod 挂不上 `cluster-operator-webhook-server-cert` | Operator 2.20+ 依赖 cert-manager 签发 webhook 证书 | `k8s-up.sh` 先装 cert-manager v1.21.3，等 webhook Ready 再 apply Operator | Operator Ready，Certificate Ready=True |
| RabbitMQ 节点 Init 失败：`configmap "rabbitmq-config" not found` | kustomize 给 ConfigMap 加了 hash 后缀，`RabbitmqCluster` 是 CRD，名字不会被改写 | 该 `configMapGenerator` 关闭 `nameSuffixHash` | 3 个 `rabbitmq-server-*` Ready |
| 新 CNPG 副本的 `pg_basebackup` 停在 “waiting for checkpoint” | 默认 `checkpoint_timeout=5min` | 改为 30s；第一次用主库 `CHECKPOINT` 立即解开 | 3 实例约 4 分钟进入 Cluster in healthy state。**PG 19 镜像可以在 CNPG 1.30.2 上完成初始化、流复制、同步复制与故障切换。** |
| k6 立刻退出 255，请求数全是 0 | k6 2.4.0 没有 `--no-summary` | 去掉该旗标 | 完整请求与对账数字如上表 |
| Redis 只删 Pod 时 `switchover_s=None` | local-path PVC 钉在原 worker，StatefulSet 在 5s 超时内拉起原主 | 演练对 Redis 先 cordon 再删，恢复时 uncordon | 7.9s 切换，0 失败 |

## K8S 实测（2026-11-26，UTC+8，20 req/s，120s，第 30 秒杀节点）

环境：同一台 box（8 CPU / 15 GB）上的 kind（1 控制面 + 3 worker）。CloudNativePG 3 实例（PG 19 镜像跑在 Operator 1.30.2 上，初始化 / 流复制 / 同步复制 / 故障切换均已跑通）、Redis 6 Pod、RabbitMQ Cluster Operator 3 节点、Strimzi 3 broker。入口经 Gateway API 入口网关 → APISIX（http://localhost:18080；该次演练是在迁移到 Gateway API 之前，入口当时是 APISIX 直接暴露）。演练脚本在命名空间 `simple` 内起带 Istio sidecar 的 k6 Pod（STRICT mTLS）。

| 组件 | 被杀节点 | 组件切换耗时 | 写成功+失败 / 读成功+失败 | 失败时间窗（相对杀节点） | 订单 DB / k6 201 | 未投递 RMQ/Kafka | inbox 缺失 | 重复投递（已去重） |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| PostgreSQL（CloudNativePG） | postgres-2 → postgres-1 | 19.8 s | 1572+349 / 440+40，503×360、504×29 | +2.1s … +25.2s | 1601 / 1572 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Redis Cluster | redis-0（副本 redis-3 提升为主） | 7.9 s | 1921+0 / 480+0 | — | 1921 / 1921 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| RabbitMQ | rabbitmq-server-0 | 1.9 s | 1920+0 / 480+0 | — | 1920 / 1920 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Kafka | simple-kafka-dual-role-1 | 1.9 s | 1921+0 / 480+0 | — | 1921 / 1921 | 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 |

读法：

- **PostgreSQL**：切换耗时与 compose（Patroni 19.8s）几乎相同。失败窗口里除 503 外还有 29 次 504（网关/网格超时）；数据库订单数比 k6 收到的 201 多 29，正好对上这 29 次——事务已提交但客户端没收到响应，Idempotency-Key 重试会回到同一订单，不算丢单。outbox / inbox 无丢失、无重复。读路径失败 40 次（BFF 经网格，比 compose 直连多了一段超时）。
- **Redis**：第一次只 `kubectl delete --force` 时，local-path PVC 把替换 Pod 钉在同一 worker，StatefulSet 在 `cluster-node-timeout`（5s）内把原主拉起来，`switchover_s` 为 None，业务仍 0 失败（缓存降级）。脚本改为先 cordon 该 worker 再删 Pod 后，副本在 7.9s 提升为主（与 compose 7.3s 接近），仍 0 失败、0 丢失。恢复时 uncordon。
- **RabbitMQ** / **Kafka**：leader 迁走分别 1.9s / 1.9s，0 失败、0 丢失、0 重复。比 compose 的 Kafka（10.2s，3 次 analytics 去重）更干净，多半是网格内客户端重连更快、且这次没有碰到 rebalance 重复投递。

部署过程中还修了两件会让集群起不来的问题，见下文「过程中修复」的 K8S 行。

## 日常处置（与告警对应）

告警组 `ha` 的逐条说明见 [alerts.md](alerts.md#ha)。集群方案与资源配额见 [middleware.md](../middleware.md)。
