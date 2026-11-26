// consumer.go —— inventory 的 RabbitMQ 事件消费与后台任务
//
//   - orderEventConsumer：order.created → 确认预占；order.cancelled → 释放预占。
//     先在同一事务里写 inventory_svc.inbox（event_id 唯一）再改库存，重复投递时直接 ack（幂等消费者）。
//   - runExpiryJob：定期 CALL inventory_svc.release_expired_reservations 释放超时预占（补偿兜底），结果写 ops.jobs。
//
// 参考：
//   amqp091-go https://pkg.go.dev/github.com/rabbitmq/amqp091-go
//   RabbitMQ 消费者确认 https://www.rabbitmq.com/docs/confirms
//   pgx 事务 https://pkg.go.dev/github.com/jackc/pgx/v5#hdr-Transactions
//   幂等消费者 https://microservices.io/patterns/communication-style/idempotent-consumer.html

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	amqp "github.com/rabbitmq/amqp091-go"
)

var (
	consumed = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "inventory_events_consumed_total",
		Help: "已消费事件数（result=applied 首次生效 / duplicate 被 inbox 去重 / failed）",
	}, []string{"event_type", "result"})
	consumeLag = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "inventory_event_lag_seconds",
		Help:    "事件从 outbox 写入到被本服务处理的端到端延迟",
		Buckets: prometheus.ExponentialBuckets(0.005, 2, 14),
	}, []string{"event_type"})
	expiryRuns = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "inventory_expiry_job_runs_total",
		Help: "过期预占释放任务运行次数",
	}, []string{"status"})
)

// orderEventConsumer 消费订单事件。幂等由 inventory_svc.inbox 保证：
// 同一事务内先 INSERT inbox（ON CONFLICT DO NOTHING），插入成功才执行业务更新，
// 因此“至少一次投递”的重复消息不会重复生效。
type orderEventConsumer struct {
	db *pgxpool.Pool
}

type orderEvent struct {
	OrderID string `json:"order_id"`
}

func (c *orderEventConsumer) Handle(ctx context.Context, d amqp.Delivery) error {
	eventType := d.Type
	if eventType == "" {
		eventType = d.RoutingKey
	}
	if d.MessageId == "" {
		// 没有 message_id 的消息无法做幂等：记录错误并 ack 丢弃，避免毒消息反复重投
		slog.ErrorContext(ctx, "message without message_id dropped", "routing_key", d.RoutingKey)
		consumed.WithLabelValues(eventType, "failed").Inc()
		return nil
	}
	var ev orderEvent
	if err := json.Unmarshal(d.Body, &ev); err != nil || ev.OrderID == "" {
		consumed.WithLabelValues(eventType, "failed").Inc()
		return fmt.Errorf("bad payload: %w", err)
	}

	applied := false
	err := pgx.BeginFunc(ctx, c.db, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx,
			`INSERT INTO inventory_svc.inbox (event_id, event_type) VALUES ($1, $2) ON CONFLICT (event_id) DO NOTHING`,
			d.MessageId, eventType)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return nil // 重复消息：已处理过
		}
		applied = true
		switch eventType {
		case "order.created":
			_, err = tx.Exec(ctx, `SELECT inventory_svc.confirm_reservation($1)`, ev.OrderID)
		case "order.cancelled":
			_, err = tx.Exec(ctx, `SELECT inventory_svc.release_reservation($1)`, ev.OrderID)
		}
		return err
	})
	if err != nil {
		consumed.WithLabelValues(eventType, "failed").Inc()
		return err
	}
	result := "duplicate"
	if applied {
		result = "applied"
	}
	consumed.WithLabelValues(eventType, result).Inc()
	// 端到端延迟：优先用毫秒级头 x-created-at-ms（AMQP timestamp 属性只有秒级精度）
	if ms, ok := d.Headers["x-created-at-ms"].(int64); ok {
		consumeLag.WithLabelValues(eventType).Observe(time.Since(time.UnixMilli(ms)).Seconds())
	} else if !d.Timestamp.IsZero() {
		consumeLag.WithLabelValues(eventType).Observe(time.Since(d.Timestamp).Seconds())
	}
	slog.InfoContext(ctx, "event processed", "event_type", eventType, "event_id", d.MessageId, "order_id", ev.OrderID,
		"result", result)
	return nil
}

// runExpiryJob 定期调用存储过程释放过期预占，并把每次运行记录到 ops.jobs（任务状态可观测）。
func runExpiryJob(ctx context.Context, db *pgxpool.Pool, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		started := time.Now()
		var released int
		err := db.QueryRow(ctx, `CALL inventory_svc.release_expired_reservations(0, 100)`).Scan(&released)
		st, detail := "succeeded", ""
		if err != nil {
			st, detail = "failed", err.Error()
			slog.Error("expiry job failed", "err", err)
		}
		expiryRuns.WithLabelValues(st).Inc()
		_, _ = db.Exec(ctx, `SELECT ops.record_job('inventory.release_expired', $1, $2, $3, $4)`, st, started, released, detail)
	}
}
