// payment_consumer.go —— order 消费支付结果事件（payment.succeeded / payment.failed）
//
// 支付成功 → 订单置为 paid；支付失败 → 取消订单并经 outbox 发出 order.cancelled（触发库存释放，见 docs/runbooks/compensation.md）。
// 先写 order_svc.inbox（event_id 唯一）再改订单状态，同一事务提交，重复投递安全。
//
// 参考：
//   amqp091-go https://pkg.go.dev/github.com/rabbitmq/amqp091-go
//   RabbitMQ 消费者确认 https://www.rabbitmq.com/docs/confirms
//   Transactional Outbox https://microservices.io/patterns/data/transactional-outbox.html

package main

import (
	"context"
	"encoding/json"
	"log/slog"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	amqp "github.com/rabbitmq/amqp091-go"

	"simple/internal/platform"
)

// paymentConsumer 消费 payment-adapter（C）发出的 payment.succeeded / payment.failed，
// 推进订单状态（Saga 的一步）：
//
//	payment.succeeded → order_svc.apply_payment(..., true)  → 订单 paid，outbox 写 order.paid
//	payment.failed    → order_svc.apply_payment(..., false) → 订单 cancelled，outbox 写 order.cancelled
//	                    （inventory 消费 order.cancelled 释放预占 = 补偿）
//
// 幂等：order_svc.inbox（event_id 主键）与业务更新在同一事务；apply_payment 对非 created 状态直接返回。
// 金额不符：apply_payment 抛错 → reject 重投（退避）→ 超过 x-delivery-limit 后进入死信队列等待人工对账。
type paymentConsumer struct {
	db *pgxpool.Pool
}

var paymentEvents = promauto.NewCounterVec(prometheus.CounterOpts{
	Name: "order_payment_events_total",
	Help: "处理的支付事件（result=paid / cancelled / duplicate / failed / noop）",
}, []string{"event_type", "result"})

type paymentEvent struct {
	PaymentID   string `json:"payment_id"`
	OrderID     string `json:"order_id"`
	AmountCents int64  `json:"amount_cents"`
}

func (c *paymentConsumer) Handle(ctx context.Context, d amqp.Delivery) error {
	eventType := d.Type
	if eventType == "" {
		eventType = d.RoutingKey
	}
	var ev paymentEvent
	if err := json.Unmarshal(d.Body, &ev); err != nil || ev.OrderID == "" || d.MessageId == "" {
		paymentEvents.WithLabelValues(eventType, "failed").Inc()
		slog.ErrorContext(ctx, "bad payment event dropped", "message_id", d.MessageId, "err", err)
		return nil // 毒消息直接确认丢弃（已打点与日志）
	}
	result := "duplicate"
	err := pgx.BeginFunc(ctx, c.db, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `INSERT INTO order_svc.inbox (event_id, event_type) VALUES ($1, $2) ON CONFLICT DO NOTHING`,
			d.MessageId, eventType)
		if err != nil || tag.RowsAffected() == 0 {
			return err
		}
		// 当前 ctx 已含 consumer span（platform.Consume 从消息头提取），注入后 order.paid/cancelled 事件继续同一条 trace
		headers, _ := json.Marshal(platform.InjectMap(ctx, nil))
		var status string
		if err := tx.QueryRow(ctx, `SELECT order_svc.apply_payment($1, $2, $3, $4, $5)`,
			ev.OrderID, ev.PaymentID, eventType == "payment.succeeded", ev.AmountCents, headers).Scan(&status); err != nil {
			return err
		}
		result = status
		return nil
	})
	if err != nil {
		paymentEvents.WithLabelValues(eventType, "failed").Inc()
		return err
	}
	paymentEvents.WithLabelValues(eventType, result).Inc()
	slog.InfoContext(ctx, "payment event processed", "event_type", eventType, "event_id", d.MessageId,
		"order_id", ev.OrderID, "result", result)
	return nil
}
