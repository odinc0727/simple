package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/twmb/franz-go/pkg/kgo"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"simple/platform"
)

// =============================================================================
// Kafka Relay（M8）：把 order_svc.outbox 中的事件"再"投递一份到 Kafka，供分析 / CDC 旁路消费
// =============================================================================
// 与 RabbitMQ relay 完全独立（各自的投递游标：status 与 kafka_published_at，见迁移 0014）：
//   - Kafka 不可用：只有 kafka_published_at 积压，下单与 RabbitMQ 主链路不受影响；
//   - RabbitMQ 不可用：Kafka 旁路照常投递。
//
// 正确性要点：
//  1. 顺序：同一订单的事件 key 相同 → 同一分区；单个 relay 按 id（UUIDv7）顺序批量发送，
//     幂等生产者保证分区内不乱序、不重复。多副本时用 pg_try_advisory_xact_lock 保证同一时刻只有一个
//     Kafka relay 在发（否则两个实例并发发送同一订单的不同事件可能乱序）。
//     https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADVISORY-LOCKS
//  2. 至少一次：整批 ProduceSync 全部成功（acks=all）才在同一事务内标记 kafka_published_at；
//     任一失败则整批不标记、下次重发 —— 已成功的记录会重复，消费端用 message-id（event_id）去重。
//  3. 不使用 FOR UPDATE：只读取 + 按 id 更新，不与 RabbitMQ relay 的 SKIP LOCKED 抢行。
// =============================================================================

var (
	kafkaPublished = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "outbox_kafka_published_total", Help: "已写入 Kafka（acks=all）的 outbox 事件数",
	}, []string{"event_type"})
	kafkaFailedBatches = promauto.NewCounter(prometheus.CounterOpts{
		Name: "outbox_kafka_failed_batches_total", Help: "写入 Kafka 失败（整批将重试）的批次数",
	})
	kafkaPending = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "outbox_kafka_pending", Help: "尚未投递到 Kafka 的 outbox 事件数（order_svc.v_outbox_kafka_status）",
	})
	kafkaOldestAge = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "outbox_kafka_oldest_pending_age_seconds", Help: "最老的未投递到 Kafka 的事件已等待秒数",
	})
)

type kafkaRelay struct {
	db       *pgxpool.Pool
	cl       *kgo.Client
	topic    string
	interval time.Duration
	batch    int

	lastError atomic.Value // string，供 /debug/outbox 展示
	leader    atomic.Bool  // 最近一次是否拿到 advisory lock
}

func newKafkaRelay(db *pgxpool.Pool, brokers []string, interval time.Duration, batch int) (*kafkaRelay, error) {
	opts := append(platform.KafkaCommonOpts(brokers, "order-relay"),
		kgo.DefaultProduceTopic(platform.OrderEventsTopic),
		kgo.RequiredAcks(kgo.AllISRAcks()), // 幂等生产者要求 acks=all（默认即如此，这里显式声明）
		kgo.ProducerLinger(5*time.Millisecond),
		kgo.ProducerBatchCompression(kgo.ZstdCompression()),
		// 不设 RecordDeliveryTimeout：franz-go 以记录的 Timestamp 计算投递超时，而这里 Timestamp = 事件创建时间
		// （outbox.created_at，供下游按事件时间分桶）。积压回填时记录"天生已超时"——实测整批立即失败
		// "records have timed out before they were able to be produced"。超时改由 ProduceSync 的 ctx 控制。
	)
	cl, err := kgo.NewClient(opts...)
	if err != nil {
		return nil, err
	}
	return &kafkaRelay{db: db, cl: cl, topic: platform.OrderEventsTopic, interval: interval, batch: batch}, nil
}

func (k *kafkaRelay) Close() { k.cl.Close() }

// Run 循环投递直到 ctx 取消；批满时立即进行下一批（积压时快速追平）。
func (k *kafkaRelay) Run(ctx context.Context) {
	backoff := k.interval
	for ctx.Err() == nil {
		n, err := k.relayOnce(ctx)
		wait := k.interval
		if err != nil {
			k.lastError.Store(err.Error())
			kafkaFailedBatches.Inc()
			slog.Error("kafka relay error", "err", err)
			backoff = min(backoff*2, 10*time.Second)
			wait = backoff
		} else {
			k.lastError.Store("")
			backoff = k.interval
			if n >= k.batch {
				continue
			}
		}
		select {
		case <-ctx.Done():
		case <-time.After(wait):
		}
	}
}

type kafkaRow struct {
	id, aggregateID, eventType string
	payload, headers           []byte
	createdAt                  time.Time
}

func (k *kafkaRelay) relayOnce(parent context.Context) (int, error) {
	// 一批最多 30s；停机时允许当前批完成
	ctx, cancel := context.WithTimeout(context.WithoutCancel(parent), 30*time.Second)
	defer cancel()

	tx, err := k.db.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck

	// 事务级 advisory lock：事务结束自动释放；拿不到说明另一个实例正在发送
	var got bool
	if err := tx.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock(hashtext('order_svc.outbox:kafka-relay'))`).Scan(&got); err != nil {
		return 0, err
	}
	k.leader.Store(got)
	if !got {
		return 0, nil
	}

	rows, err := tx.Query(ctx, `
		SELECT id::text, aggregate_id::text, event_type, payload, headers, created_at
		  FROM order_svc.outbox
		 WHERE kafka_published_at IS NULL
		 ORDER BY id
		 LIMIT $1`, k.batch)
	if err != nil {
		return 0, err
	}
	msgs, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (kafkaRow, error) {
		var m kafkaRow
		err := row.Scan(&m.id, &m.aggregateID, &m.eventType, &m.payload, &m.headers, &m.createdAt)
		return m, err
	})
	if err != nil || len(msgs) == 0 {
		return 0, err
	}

	recs := make([]*kgo.Record, len(msgs))
	ids := make([]string, len(msgs))
	for i, m := range msgs {
		r := &kgo.Record{
			Topic:     k.topic,
			Key:       []byte(m.aggregateID), // 同一订单 → 同一分区
			Value:     m.payload,
			Timestamp: m.createdAt,
			Headers: []kgo.RecordHeader{
				{Key: "event-type", Value: []byte(m.eventType)},
				{Key: "message-id", Value: []byte(m.id)},
				{Key: "created-at-ms", Value: []byte(strconv.FormatInt(m.createdAt.UnixMilli(), 10))},
				{Key: "content-type", Value: []byte("application/json")},
			},
		}
		// producer span：父节点为下单请求（outbox.headers.traceparent），再把自身注入 Kafka 头
		strs := map[string]string{}
		var raw map[string]any
		if json.Unmarshal(m.headers, &raw) == nil {
			for hk, hv := range raw {
				strs[hk] = fmt.Sprint(hv)
			}
		}
		pctx, span := platform.Tracer().Start(platform.ExtractMap(ctx, strs), "publish "+m.eventType,
			trace.WithSpanKind(trace.SpanKindProducer),
			trace.WithAttributes(attribute.String("messaging.system", "kafka"),
				attribute.String("messaging.destination.name", k.topic),
				attribute.String("messaging.message.id", m.id),
				attribute.String("messaging.kafka.message.key", m.aggregateID)))
		otel.GetTextMapPropagator().Inject(pctx, platform.KafkaHeaderCarrier{R: r})
		span.End()
		recs[i], ids[i] = r, m.id
	}

	if err := k.cl.ProduceSync(ctx, recs...).FirstErr(); err != nil {
		return 0, fmt.Errorf("produce %d records: %w", len(recs), err)
	}
	if _, err := tx.Exec(ctx, `UPDATE order_svc.outbox SET kafka_published_at = clock_timestamp() WHERE id = ANY($1::uuid[])`, ids); err != nil {
		return 0, err
	}
	if err := tx.Commit(ctx); err != nil {
		return 0, err
	}
	for _, m := range msgs {
		kafkaPublished.WithLabelValues(m.eventType).Inc()
	}
	return len(msgs), nil
}

// RunBacklogGauge 每 5 秒刷新 Kafka 积压指标。
func (k *kafkaRelay) RunBacklogGauge(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		var n, age int64
		if err := k.db.QueryRow(ctx, `SELECT pending, oldest_age_seconds FROM order_svc.v_outbox_kafka_status`).Scan(&n, &age); err == nil {
			kafkaPending.Set(float64(n))
			kafkaOldestAge.Set(float64(age))
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Status 供 /debug/outbox 展示。
func (k *kafkaRelay) Status() map[string]any {
	if k == nil {
		return map[string]any{"enabled": false}
	}
	le, _ := k.lastError.Load().(string)
	return map[string]any{"enabled": true, "topic": k.topic, "leader": k.leader.Load(), "last_error": le}
}
