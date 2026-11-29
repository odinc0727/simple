package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	amqp "github.com/rabbitmq/amqp091-go"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"simple/platform"
)

// =============================================================================
// Outbox Relay：把 order_svc.outbox 中 pending 的事件可靠投递到 RabbitMQ
// =============================================================================
// 正确性要点：
//  1. 多实例并发安全：SELECT ... FOR UPDATE SKIP LOCKED，每个实例抢占不同的行
//     https://www.postgresql.org/docs/current/sql-select.html#SQL-FOR-UPDATE-SHARE
//  2. 至少一次：只有收到 broker 的 publisher confirm(ack) 才把行标记为 published；
//     若进程在“已 ack 未提交”之间崩溃，事件会被再次投递 —— 消费端用 inbox 去重
//     https://www.rabbitmq.com/docs/confirms#publisher-confirms
//  3. 持久化：DeliveryMode=Persistent + quorum 队列
//  4. 失败退避：attempt_count+1，available_at = now() + min(2^attempt, 300) 秒；超过 10 次标记 dead
//  5. 不可路由兜底：RabbitMQ 策略为 simple.events 设置 alternate-exchange，没有队列绑定的事件进入
//     simple.events.unrouted 队列（策略在 deploy/compose/rabbitmq/definitions.json 中定义）
//     https://www.rabbitmq.com/docs/ae
// =============================================================================

var (
	outboxPublished = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "outbox_published_total", Help: "已成功投递（收到 confirm）的 outbox 事件数",
	}, []string{"event_type"})
	outboxFailed = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "outbox_publish_failed_total", Help: "投递失败（将退避重试）的 outbox 事件数",
	}, []string{"event_type"})
	outboxMessages = promauto.NewGaugeVec(prometheus.GaugeOpts{
		Name: "outbox_messages", Help: "order_svc.outbox 中各状态的消息数（pending/dead 精确计数，published 为 reltuples 估算）",
	}, []string{"status"})
	outboxOldestAge = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "outbox_oldest_pending_age_seconds", Help: "最老的 pending 消息已等待的秒数（积压告警用）",
	})
	relayBatchSeconds = promauto.NewHistogram(prometheus.HistogramOpts{
		Name: "outbox_relay_batch_seconds", Help: "relay 每批处理耗时",
		Buckets: prometheus.ExponentialBuckets(0.001, 2, 14),
	})
)

const maxAttempts = 10

type outboxRelay struct {
	db       *pgxpool.Pool
	broker   *platform.Broker
	interval time.Duration
	batch    int

	ch *amqp.Channel

	// 供 /debug/outbox 展示的运行状态
	lastRunAt     atomic.Int64
	lastBatchSize atomic.Int64
	lastError     atomic.Value // string
}

// Run 循环投递直到 ctx 取消。批满时立即进行下一批，否则等待 interval。
func (r *outboxRelay) Run(ctx context.Context) {
	backoff := r.interval
	for ctx.Err() == nil {
		n, err := r.relayOnce(ctx)
		r.lastRunAt.Store(time.Now().UnixMilli())
		r.lastBatchSize.Store(int64(n))
		wait := r.interval
		if err != nil {
			r.lastError.Store(err.Error())
			slog.Error("outbox relay error", "err", err)
			backoff = min(backoff*2, 10*time.Second)
			wait = backoff
		} else {
			r.lastError.Store("")
			backoff = r.interval
			if n >= r.batch {
				continue
			}
		}
		select {
		case <-ctx.Done():
		case <-time.After(wait):
		}
	}
	if r.ch != nil {
		_ = r.ch.Close()
	}
}

func (r *outboxRelay) channel() (*amqp.Channel, error) {
	if r.ch != nil && !r.ch.IsClosed() {
		return r.ch, nil
	}
	ch, err := r.broker.Channel()
	if err != nil {
		return nil, err
	}
	if err := platform.DeclareExchanges(ch); err != nil {
		return nil, err
	}
	if err := ch.Confirm(false); err != nil { // 开启 publisher confirms
		return nil, err
	}
	r.ch = ch
	return ch, nil
}

type outboxRow struct {
	id        string
	eventType string
	payload   []byte
	headers   []byte
	createdAt time.Time
}

func (r *outboxRelay) relayOnce(parent context.Context) (int, error) {
	start := time.Now()
	defer func() { relayBatchSeconds.Observe(time.Since(start).Seconds()) }()

	ch, err := r.channel()
	if err != nil {
		return 0, fmt.Errorf("amqp channel: %w", err)
	}
	// 一批最多 10s；停机时允许当前批完成（WithoutCancel）
	ctx, cancel := context.WithTimeout(context.WithoutCancel(parent), 10*time.Second)
	defer cancel()

	tx, err := r.db.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck // 已提交时 Rollback 是无害的空操作

	rows, err := tx.Query(ctx, `
		SELECT id::text, event_type, payload, headers, created_at
		  FROM order_svc.outbox
		 WHERE status = 'pending' AND available_at <= clock_timestamp()
		 ORDER BY available_at, id
		 LIMIT $1
		 FOR UPDATE SKIP LOCKED`, r.batch)
	if err != nil {
		return 0, err
	}
	msgs, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (outboxRow, error) {
		var m outboxRow
		err := row.Scan(&m.id, &m.eventType, &m.payload, &m.headers, &m.createdAt)
		return m, err
	})
	if err != nil || len(msgs) == 0 {
		return 0, err
	}

	// 先全部异步发布，再统一等待 confirm（流水线化，吞吐远高于逐条等待）
	confirms := make([]*amqp.DeferredConfirmation, len(msgs))
	pubErrs := make([]error, len(msgs))
	for i, m := range msgs {
		// AMQP 的 timestamp 属性只有秒级精度，另外放一个毫秒级创建时间头，供消费端计算端到端延迟
		hdr := amqp.Table{"x-created-at-ms": m.createdAt.UnixMilli()}
		var raw map[string]any
		strs := map[string]string{}
		if json.Unmarshal(m.headers, &raw) == nil {
			for k, v := range raw {
				hdr[k] = fmt.Sprint(v)
				strs[k] = fmt.Sprint(v)
			}
		}
		// producer span：父节点是下单请求的 span（来自 outbox.headers.traceparent），
		// 然后把 producer span 自身注入消息头，消费端的 consumer span 挂在它下面
		pctx, span := platform.Tracer().Start(platform.ExtractMap(ctx, strs), "publish "+m.eventType,
			trace.WithSpanKind(trace.SpanKindProducer),
			trace.WithAttributes(attribute.String("messaging.system", "rabbitmq"),
				attribute.String("messaging.destination.name", platform.EventsExchange),
				attribute.String("messaging.message.id", m.id)))
		otel.GetTextMapPropagator().Inject(pctx, platform.AMQPCarrier(hdr))
		span.End()
		confirms[i], pubErrs[i] = ch.PublishWithDeferredConfirmWithContext(ctx, platform.EventsExchange, m.eventType, false, false,
			amqp.Publishing{
				ContentType:  "application/json",
				DeliveryMode: amqp.Persistent,
				MessageId:    m.id, // = event_id，消费端 inbox 去重键
				Type:         m.eventType,
				Timestamp:    m.createdAt,
				AppId:        "order",
				Headers:      hdr,
				Body:         m.payload,
			})
	}

	var okIDs, failIDs []string
	var lastErr string
	for i, m := range msgs {
		acked := false
		if pubErrs[i] == nil && confirms[i] != nil {
			acked, pubErrs[i] = confirms[i].WaitContext(ctx)
		}
		if acked {
			okIDs = append(okIDs, m.id)
			outboxPublished.WithLabelValues(m.eventType).Inc()
		} else {
			failIDs = append(failIDs, m.id)
			outboxFailed.WithLabelValues(m.eventType).Inc()
			lastErr = fmt.Sprint(pubErrs[i])
		}
	}

	if len(okIDs) > 0 {
		if _, err := tx.Exec(ctx, `UPDATE order_svc.outbox SET status = 'published', published_at = clock_timestamp()
		                            WHERE id = ANY($1::uuid[])`, okIDs); err != nil {
			return 0, err
		}
	}
	if len(failIDs) > 0 {
		if _, err := tx.Exec(ctx, `
			UPDATE order_svc.outbox
			   SET attempt_count = attempt_count + 1,
			       last_error    = $2,
			       available_at  = clock_timestamp() + make_interval(secs => least(power(2, attempt_count + 1), 300)),
			       status        = CASE WHEN attempt_count + 1 >= $3 THEN 'dead' ELSE 'pending' END
			 WHERE id = ANY($1::uuid[])`, failIDs, lastErr, maxAttempts); err != nil {
			return 0, err
		}
		_ = ch.Close() // channel 可能已损坏，下一批重建
		r.ch = nil
	}
	if err := tx.Commit(ctx); err != nil {
		return 0, err
	}
	if len(failIDs) > 0 {
		return len(msgs), fmt.Errorf("%d events failed to publish: %s", len(failIDs), lastErr)
	}
	return len(msgs), nil
}

// RunBacklogGauge 每 5 秒刷新 outbox 积压指标。
func (r *outboxRelay) RunBacklogGauge(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		r.refreshGauges(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func (r *outboxRelay) refreshGauges(ctx context.Context) {
	// 只扫 pending / dead（有部分索引，行数通常很少）。published 用 reltuples 估计：
	// 对已投递的大表做 GROUP BY 在压测中曾到 1.3s，拖垮同时进行的 reserve_stock。
	// pg_class.reltuples：https://www.postgresql.org/docs/current/catalog-pg-class.html
	rows, err := r.db.Query(ctx, `
		SELECT status, count(*)::bigint,
		       coalesce(extract(epoch FROM clock_timestamp() - min(created_at))::bigint, 0)
		  FROM order_svc.outbox
		 WHERE status = 'pending'
		 GROUP BY status
		 UNION ALL
		SELECT status, count(*)::bigint,
		       coalesce(extract(epoch FROM clock_timestamp() - min(created_at))::bigint, 0)
		  FROM order_svc.outbox
		 WHERE status = 'dead'
		 GROUP BY status`)
	if err != nil {
		return
	}
	defer rows.Close()
	seen := map[string]bool{}
	var pending, dead int64
	for rows.Next() {
		var st string
		var n, age int64
		if rows.Scan(&st, &n, &age) == nil {
			outboxMessages.WithLabelValues(st).Set(float64(n))
			seen[st] = true
			if st == "pending" {
				pending = n
				outboxOldestAge.Set(float64(age))
			}
			if st == "dead" {
				dead = n
			}
		}
	}
	if rows.Err() != nil {
		return // 读取途中连接断开：保留上次的值，而不是把未读到的状态清零
	}
	for _, st := range []string{"pending", "dead"} {
		if !seen[st] {
			outboxMessages.WithLabelValues(st).Set(0)
			if st == "pending" {
				outboxOldestAge.Set(0)
			}
		}
	}
	var est int64
	if err := r.db.QueryRow(ctx, `SELECT greatest(0, reltuples::bigint) FROM pg_class WHERE oid = 'order_svc.outbox'::regclass`).Scan(&est); err == nil {
		pub := est - pending - dead
		if pub < 0 {
			pub = 0
		}
		outboxMessages.WithLabelValues("published").Set(float64(pub))
	}
}

// runArchiveJob 每 interval 把 1 天前已投递的 outbox 行搬到按月分区的归档表，并记录到 ops.jobs。
// requireKafka：启用 Kafka 旁路时，只归档 RabbitMQ 与 Kafka 都已投递的行（order_svc.archive_published_outbox，services/order/migrations/0027_order_owned_archive_and_reads.sql）。
func runArchiveJob(ctx context.Context, db *pgxpool.Pool, interval time.Duration, requireKafka bool) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		started := time.Now()
		var moved int
		err := db.QueryRow(ctx, `CALL order_svc.archive_published_outbox(interval '1 day', $1, 0)`, requireKafka).Scan(&moved)
		st, detail := "succeeded", ""
		if err != nil {
			st, detail = "failed", err.Error()
			slog.Error("outbox archive job failed", "err", err)
		}
		_, _ = db.Exec(ctx, `SELECT ops.record_job('order.archive_outbox', $1, $2, $3, $4)`, st, started, moved, detail)
	}
}
