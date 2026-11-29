# 压测（k6）

脚本（`e2e/loadtest/`，k6 `grafana/k6:2.4.0`，constant-arrival-rate 开环模型，
https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/constant-arrival-rate/）：

| 脚本 | 目标 | 流量 |
| --- | --- | --- |
| `order.js` | order REST（:8080） | 下单为主，验证 outbox / 消费链路在压力下的表现 |
| `graphql.js` | BFF GraphQL（直连 `bff:4000` 或经 APISIX） | 25% 类目列表（一半再翻第 2 页）、20% 搜索、15% 商品详情 + 相似推荐、30% 我的订单（1/3 再看订单详情与时间线）、10% 下单；429 单独计数 |

参数：`-e RATE=200 -e DURATION=60s -e BASE_URL=… -e LOADTEST_KEY=… -e HOT_DATA=…`；`graphql.js` 另有 `-e WRITE_RATIO=0.1`
（下单占比，默认 10%；`WRITE_RATIO=1` 时全部是下单，`RATE` 就是每秒下单数）。

注意两种“每秒 300”：默认混合流量下 `RATE=300` 是每秒 300 次迭代、其中约 30 单/秒；`WRITE_RATIO=1 RATE=300` 才是每秒 300 单。

### 按真实数据集的热度抽样

两份脚本都通过 `e2e/loadtest/lib/hot.js` 读取 `e2e/loadtest/data/hot.json`（k6 `SharedArray`，所有 VU 共享一份内存）：
商品按历史销量加权（热卖品更常被买 / 被看）、客户按历史订单数加权（封顶 30，避开“每分钟 30 单”的业务配额）、
收货地址用客户自己的城市坐标、搜索词取商品主体词（整词 + 末两字）。文件不存在时退回 0008 的固定种子（全新环境的冒烟可直接跑）。

```bash
e2e/seed/seed-load.sh                 # 生成并加载 medium 数据集（约 3 分钟），导出 e2e/loadtest/data/hot.json
e2e/seed/seed-restock.sh              # 多轮 300/s 压测前补货（否则约 5 轮后热卖 SKU 售罄，下单 409），并重新导出 hot.json
docker compose -f deploy/compose/compose.yaml --profile load run --rm -e RATE=300 -e DURATION=120s k6 run /scripts/order.js
docker compose -f deploy/compose/compose.yaml --profile load run --rm -e RATE=100 -e DURATION=120s \
  -e BASE_URL=http://bff:4000 k6 run /scripts/graphql.js
e2e/reconcile.sh "<压测开始时间>"   # 订单 / outbox / Kafka / 3 个 inbox / 预占 / 库存 / 重复通知逐项对账，最后输出 RECONCILE OK
```

真实数据集上的实测（300/s × 120s 三轮，0 失败、对账全 0、Kafka lag 0）与慢查询取证见
[docs/db-performance.md](../db-performance.md#6-回归全部修复后300s--120s)。

K8S（CNPG）：`e2e/seed/seed-load.sh --target k8s`、`e2e/seed/seed-restock.sh --target k8s`（经 `kubectl exec` 到当前主库执行；
K8S 导出 1 万个客户样本，使 hot.json 小于 ConfigMap 的 1 MiB 上限），然后
`kubectl -n simple create configmap k6-hot --from-file=hot.json=e2e/loadtest/data/hot.json --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -`，
k6 Job 把它挂到 `/scripts/data`（`optional: true`，不存在时用固定种子）。K8S 路径已在 2026-11-27 实测：`seed-load.sh --target k8s`（COPY 71s、校验、VACUUM ANALYZE 10s）→ `seed-restock.sh --target k8s` → 创建 `k6-hot`（800 KB）。**ConfigMap 注解上限**：`kubectl apply` 的 client-side 模式会把整个对象写进 last-applied 注解（上限 256 KB）而报 `Too long`，上面的命令改用 `kubectl apply --server-side --force-conflicts -f -`（或首次直接 `kubectl create configmap`）。

## compose（实测）

```console
$ docker compose -f deploy/compose/compose.yaml --profile load run --rm \
    -e BASE_URL=http://bff:4000 -e RATE=200 -e DURATION=30s k6 run --quiet /scripts/graphql.js
  █ THRESHOLDS
    http_req_duration{op:placeOrder}   ✓ 'p(95)<500' p(95)=12.53ms
    http_req_duration{op:products}     ✓ 'p(95)<300' p(95)=10.95ms
    http_req_failed{expected_response:true} ✓ 'rate<0.01' rate=0.00%
    checks_succeeded...: 100.00% 6001 out of 6001
    http_req_duration..: avg=6ms med=2.94ms p(90)=6.36ms p(95)=10.35ms max=236.52ms
    http_reqs..........: 6001   200.001001/s

$ docker compose -f deploy/compose/compose.yaml --profile load run --rm -e RATE=300 -e DURATION=30s k6 run /scripts/order.js
# 实测（C/C++ 埋点接入后）：18002 请求，0% 失败，p95 6ms，order_place p95 8.81ms，C/C++ 服务无重启
```

## K8S：集群内 Job，经 Gateway API 入口网关 → APISIX + 免限流消费者（实测）

为什么在集群内跑：从宿主机经 kind 端口映射压测，瓶颈常在 docker-proxy / NodePort，而不是被测系统。

为什么需要"免限流消费者"：APISIX 普通 GraphQL 路由按客户端 IP 限流（limit-req / limit-count），
集群内 k6 只有一个 Pod IP，会被很快限到 ~20 rps。`deploy/k8s/gateway/apisix.yaml` 中：

- （仅 K8S：compose 没有 APISIX。）路由 `graphql-loadtest`：`priority: 10`，`vars: [["http_x_loadtest_key", "~~", ".+"]]`（只有带头的请求命中）；
- `key-auth`（header `x-loadtest-key`）→ 消费者 `loadtest`，`limit-count` 按 `consumer_name` 计数、上限 1,000,000；
- 该路由 opentelemetry 采样率 1%（避免压测流量淹没 Tempo）；
- 密钥不在仓库里：`scripts/gen-secrets.py` 生成 `LOADTEST_KEY`（`deploy/compose/.env`），`scripts/k8s-secrets.sh` 把它写入
  `gateway/apisix-secrets`（APISIX 在 `apisix.yaml` 中以环境变量引用）与 `simple/k6-loadtest`（k6 Job 的环境变量）。
  生产做法见 [docs/secrets.md](../secrets.md)。

路由行为（实测）：

```console
# 无 key，并发 50 发 100 个请求 → 普通路由限流
13 × 200, 87 × 429
# 正确 key（-H "x-loadtest-key: $LOADTEST_KEY"，先 source deploy/compose/.env）→ 100 × 200
# 错误 key → 401 {"message":"Invalid API key in request"}
```

运行 Job：

```console
$ kustomize build --load-restrictor LoadRestrictionsNone e2e/loadtest/k8s | kubectl apply -f -
$ kubectl -n simple logs -f job/k6-graphql
  █ THRESHOLDS
    http_req_duration{op:placeOrder}   ✓ 'p(95)<500' p(95)=24.08ms
    http_req_duration{op:products}     ✓ 'p(95)<300' p(95)=11.23ms
    http_req_failed{expected_response:true} ✓ 'rate<0.01' rate=0.00%
    checks_failed......: 0.00%   0 out of 12001
    http_req_duration..: avg=7.39ms med=5.99ms p(90)=11.48ms p(95)=13.71ms max=162.59ms
    http_reqs..........: 12001  199.9946/s
# 2026-11-25（UTC-8）key 改由 Secret 注入、集群加入 Kafka 后重跑：12001 请求 0 失败，p95 23.29ms，
#   placeOrder p95 34.36ms，products p95 23.36ms；之后 outbox 1097 = Kafka LOG-END 1097 = analytics inbox 1097
$ kubectl -n simple delete job k6-graphql      # 重跑前删除（Job 不可变）
```

（`--load-restrictor LoadRestrictionsNone`：Job 通过 configMapGenerator 引用仓库根目录 `e2e/loadtest/graphql.js`，
默认的 kustomize 安全限制不允许引用 kustomization 目录之外的文件。）

Job 的 Pod 设置 `sidecar.istio.io/inject: "false"`：压测客户端不进网格，避免 sidecar 占用 CPU 干扰结果、
以及 Job 结束后 sidecar 不退出导致 Job 不完成。

### K8S 容量与 HPA（2026-11-27，kind 4 节点跑在 8 核 / 15 GiB 的单机上，medium 数据集，HPA 已启用）

| 场景（集群内 k6 Job，经入口网关） | 结果 |
| --- | --- |
| 混合 `RATE=300` × 120s（约 30 单/秒） | 44224 请求 0 失败，36001 次迭代（300.0/s），p95 15.03ms，placeOrder p95 31.64ms；3599 单，`e2e/reconcile.sh --target k8s` → RECONCILE OK |
| 纯下单 `WRITE_RATIO=1 RATE=60` × 60s | 3601 单 0 失败，placeOrder p95 35.27ms |
| 纯下单 `RATE=100` × 60s | 6001 单 0 失败，placeOrder p95 35.81ms |
| 纯下单 `RATE=150` × 60s（order 已扩到 3、inventory 2→3、bff 3） | 14.2% 检查失败（349 个 HTTP 失败 + 857 个业务错误），丢弃 515 次迭代，placeOrder p95 3.01s |
| 纯下单 `RATE=300` × 120s | 65.5% 检查失败，APISIX 返回 503 约 1 万次，丢弃 8067 次迭代 |

- 纯下单的瓶颈在 order → inventory 的预占：失败时 order 日志是 `inventory reserve failed`（DeadlineExceeded / Canceled），
  随后 bff → order 出现 `UO`（连接池溢出）/`UT`，再被异常检测摘除（`UH`），APISIX → bff 也变成 `UH` 503（`istio_requests_total` 按 response_flags 统计）。
  这是保护机制在超载时按设计削峰；在这台机器上能稳定承受的纯下单速率在 100 到 150 单/秒之间，没有再细分。
- HPA 实测扩容（`kubectl get events --field-selector reason=SuccessfulRescale`）：bff 1→3、order 1→2→3、inventory 1→2→3、notification 1→3；
  负载结束约 3 分钟（`scaleDown.stabilizationWindowSeconds: 180`）后缩回 1。入口网关与 APISIX 在混合 300/s 下 CPU 为 75% / 71%（目标 80%），没有扩容。
- 辅助：`kubectl get hpa -A -w`；扩容事件见上；HPA 告警 `HpaMaxedOut` / `HpaMetricsUnavailable`（docs/runbooks/alerts.md）。

## 观察什么

- Grafana（compose :3000 / kind :13000）"simple 总览"：QPS、p95、错误率、降级计数、outbox 积压；
- `outbox_oldest_pending_age_seconds`：压测时应保持在秒级，持续增长说明 relay / broker 跟不上；
- RabbitMQ 队列深度：`scripts/dlq.sh list`（consumers 与 messages）；
- Envoy：`kubectl exec <pod> -c istio-proxy -- pilot-agent request GET stats | grep -E 'overflow|outlier'`；
- 压测后跑一次 `e2e/smoke.sh` 确认功能正常。
