# 补偿流程（Saga）

下单是跨服务的本地事务序列（编排式 saga，orchestrator = order 服务）：

```text
计价(pricing) → 风控(risk) → 预占库存(inventory.Reserve, TTL 15min)
  → 订单+明细+outbox 同事务落库(order_svc.place_order)
  → order.created → inventory 确认预占(confirmed)、notification 发通知
支付回调(payment-adapter) → payment.succeeded / payment.failed → order 消费
  → paid / cancelled → order.paid / order.cancelled → inventory 确认 / 释放预占、notification 发通知
```

| 失败点 | 补偿动作 | 兜底 |
| --- | --- | --- |
| 预占成功后订单落库失败 | `compensate()`：后台调用 `inventory.Release`（独立 2s 超时） | 预占 TTL 到期 → `release_expired_reservations` 定时任务 |
| 预占调用超时（结果未知） | 同上（可能已预占） | 同上 |
| 幂等重放（同一 Idempotency-Key） | 释放本次多出的预占，返回原订单 | 同上 |
| 支付失败 | 订单 `cancelled` → `order.cancelled` → 释放预占、发取消通知 | 消息重投 / DLQ（见 outbox-dlq.md） |

相关指标：`order_compensation_total{result="ok|failed"}`、`order_place_total{result}`。

## 演练 1：支付失败 → 取消 → 释放预占 → 取消通知（compose 实测）

`scripts/smoke.sh` 第 8 步自动执行（HMAC 签名的 `status=failed` 回调）；事后核对：

```console
$ psql -c "select status from order_svc.orders where id='01a2140a-60ef-7a14-87a6-432e2b4f14d3'"
cancelled
$ psql -c "select event_type, status from order_svc.outbox where aggregate_id='01a2140a-60ef-…' order by created_at"
order.created|published
order.cancelled|published
$ psql -c "select event_type from payment_svc.outbox where payload->>'order_id'='01a2140a-60ef-…'"
payment.failed
$ psql -c "select product_id, status, quantity from inventory_svc.reservations where order_id='01a2140a-60ef-…'"
019abb00-0000-7000-8000-000000000102|released|1
$ psql -c "select template from notification_svc.notifications where order_id='01a2140a-60ef-…'"
order_cancelled
order_created
```

## 演练 2：预占后订单落库失败 → 释放预占（compose 实测）

用一个永远不满足的 CHECK 约束让 `place_order` 失败（`NOT VALID` 不检查已有行，只拦截新写入）：

```console
$ psql -c "ALTER TABLE order_svc.orders ADD CONSTRAINT drill_block CHECK (false) NOT VALID"
$ curl -s -X POST localhost:8081/v1/orders -d '{"customer_id":"019abb00-…-000000000002","items":[{"product_id":"019abb00-…-000000000105","quantity":2}],"ship_to":{"lon":116.40,"lat":39.90}}'
{ "code": "Internal", "error": "internal error (trace_id=f928c03d61733d2375f8ad6897b4e75e)" }      # HTTP 500
$ psql -c "ALTER TABLE order_svc.orders DROP CONSTRAINT drill_block"

$ curl -s localhost:8081/metrics | grep ^order_compensation_total
order_compensation_total{result="ok"} 1
$ psql -c "SELECT r.order_id, r.status, (o.id IS NOT NULL) AS order_exists
           FROM inventory_svc.reservations r LEFT JOIN order_svc.orders o ON o.id = r.order_id
           WHERE r.created_at > now() - interval '20 seconds'"
01a2140b-69cd-789e-8d02-cb4bfa3d9fce|released|f          # 预占已释放，订单不存在
```

服务端日志（按 trace_id 在 Loki / Tempo 中检索）：

```text
order-1 | "level":"ERROR","msg":"place order failed","err":"ERROR: new row for relation \"orders\" violates check constraint \"drill_block\" (SQLSTATE 23514)","trace_id":"f928c03d61733d2375f8ad6897b4e75e"
```

> 演练中发现：原实现把 SQL 报错原文（含约束名）透传给客户端。已修复（commit `fix(order)`）：
> 对外只返回 `internal error (trace_id=…)`，细节进日志。

## 演练 3：补偿调用也失败 → TTL 兜底（compose 实测）

`compensate()` 失败只记 `order_compensation_total{result="failed"}` 与告警日志，不阻塞请求；
预占带过期时间，inventory 每 30s 执行 `CALL inventory_svc.release_expired_reservations()`（结果写 `ops.jobs`）。
直接用 2 秒 TTL 模拟一个"孤儿预占"：

```console
$ psql -c "select warehouse_code, quantity from inventory_svc.reserve_stock('01a2140b-b944-…', '[{\"product_id\":\"019abb00-…-000000000105\",\"quantity\":3}]', 121.47, 31.23, interval '2 seconds')"
SH|3
$ psql -c "select status, expires_at - created_at from inventory_svc.reservations where order_id='01a2140b-b944-…'"
held|00:00:01.999999
$ sleep 3; psql -c "CALL inventory_svc.release_expired_reservations()"
1
$ psql -c "select status from inventory_svc.reservations where order_id='01a2140b-b944-…'"
expired
$ psql -c "select job_name, status, affected, finished_at from ops.jobs where job_name like 'inventory.%' order by finished_at desc limit 1"
inventory.release_expired|succeeded|0|2026-11-25 18:50:34.704225+00
```

## 排查清单

1. `order_compensation_total{result="failed"}` 增长 → inventory 不可用或超时，检查 inventory 与 mesh 熔断；
2. 存在 `held` 且已过期的预占 → 检查 `ops.jobs` 中 `inventory.release_expired` 是否在运行：
   `SELECT count(*) FROM inventory_svc.reservations WHERE status='held' AND quantity > 0 AND expires_at < now();`
   （`quantity > 0` 恒成立，但带上它才能命中部分索引 `reservations_held_expires_idx`，见 0018 与 docs/db-performance.md）
3. 订单停在 `created`（未支付）很久 → 支付回调未到达或 `payment.*` 事件在 DLQ：`scripts/dlq.sh peek order.payment-events.dlq`。
