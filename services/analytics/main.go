// analytics —— 订单事件分析消费者（Go，M8 Kafka 旁路）
//
// 职责：
//   - 以消费组 analytics 消费 Kafka 主题 simple.order-events（由 order 服务的 Kafka relay 从 outbox 投递）
//   - 按"天(UTC) × 事件类型"聚合事件数与金额，写入 analytics_svc.order_events_daily
//   - analytics_svc.inbox 以 event_id（Kafka 头 message-id）去重：Kafka 至少一次 + 再均衡都会产生重复
//
// 位移语义（至少一次）：一批记录全部处理并提交数据库事务后，才 CommitRecords；
// kgo.BlockRebalanceOnPoll 保证处理期间不会发生再均衡（处理完显式 AllowRebalance），
// 避免"分区已被收回但位移还没提交"导致的大量重复。
//
//	https://pkg.go.dev/github.com/twmb/franz-go/pkg/kgo#BlockRebalanceOnPoll
//
// 无法解析的消息：记录指标与日志后跳过（分析旁路不阻塞后续数据；Kafka 没有内建 DLQ，
// 原始消息仍保留在主题中直到保留期结束，可按 offset 重读排查）。
//
// 端口 :8080  /healthz /readyz（postgres + kafka）/metrics /debug/pprof/*
// 环境变量：DATABASE_URL、KAFKA_BROKERS、KAFKA_GROUP（默认 analytics）、HTTP_ADDR、LOG_LEVEL
package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/twmb/franz-go/pkg/kgo"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"

	"simple/internal/platform"
)

var (
	consumed = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "analytics_events_total", Help: "处理的 Kafka 事件数（result: applied / duplicate / invalid）",
	}, []string{"event_type", "result"})
	lagSeconds = promauto.NewHistogram(prometheus.HistogramOpts{
		Name: "analytics_event_lag_seconds", Help: "事件创建（outbox.created_at）到分析落库的端到端延迟",
		Buckets: prometheus.ExponentialBuckets(0.01, 2, 16),
	})
	batchRecords = promauto.NewHistogram(prometheus.HistogramOpts{
		Name: "analytics_poll_batch_records", Help: "每次 poll 得到的记录数",
		Buckets: prometheus.ExponentialBuckets(1, 2, 12),
	})
)

func main() {
	log := platform.NewLogger("analytics")
	ctx := context.Background()
	shutdownTracing := platform.InitTracing(ctx, "analytics")

	pool, err := platform.NewPool(ctx, platform.Env("DATABASE_URL",
		"postgres://analytics_svc:analytics_svc@postgres:5432/simple?application_name=analytics"))
	if err != nil {
		log.Error("postgres unavailable", "err", err)
		os.Exit(1)
	}
	brokers := platform.KafkaBrokers(platform.Env("KAFKA_BROKERS", "kafka:9092"))
	cl, err := kgo.NewClient(append(platform.KafkaCommonOpts(brokers, "analytics"),
		kgo.ConsumerGroup(platform.Env("KAFKA_GROUP", "analytics")),
		kgo.ConsumeTopics(platform.OrderEventsTopic),
		kgo.ConsumeResetOffset(kgo.NewOffset().AtStart()), // 新消费组从最早位移开始（回放历史）
		kgo.DisableAutoCommit(),
		kgo.BlockRebalanceOnPoll(),
	)...)
	if err != nil {
		log.Error("kafka client", "err", err)
		os.Exit(1)
	}

	ops := platform.NewOpsServer(
		platform.ReadinessCheck{Name: "postgres", Check: pool.Ping},
		platform.ReadinessCheck{Name: "kafka", Check: cl.Ping},
	)
	app := &platform.App{
		Name:     "analytics",
		Ops:      ops,
		HTTPAddr: platform.Env("HTTP_ADDR", ":8080"),
		Workers:  []func(context.Context){func(ctx context.Context) { consume(ctx, cl, pool) }},
		Cleanup: []func(){func() {
			cl.Close() // 离开消费组（LeaveGroup），分区立即被重新分配，无需等会话超时
			slog.Info("kafka client closed")
		}, pool.Close, platform.FlushTracing(shutdownTracing)},
	}
	if err := app.Run(); err != nil {
		slog.Error("exited with error", "err", err)
		os.Exit(1)
	}
}

func consume(ctx context.Context, cl *kgo.Client, db *pgxpool.Pool) {
	slog.Info("consuming", "topic", platform.OrderEventsTopic)
	for ctx.Err() == nil {
		fetches := cl.PollRecords(ctx, 500)
		if fetches.IsClientClosed() || ctx.Err() != nil {
			// 必须放开再均衡：否则 Cleanup 中 cl.Close() 离开消费组时会等待 AllowRebalance 而卡死
			// （实测：docker compose stop 卡满 25s 宽限期后被 SIGKILL，消费组保持 Stable 直到会话超时）
			cl.AllowRebalance()
			slog.Info("consumer stopped")
			return
		}
		fetches.EachError(func(t string, p int32, err error) {
			slog.Warn("fetch error", "topic", t, "partition", p, "err", err)
		})
		recs := fetches.Records()
		if len(recs) == 0 {
			cl.AllowRebalance()
			continue
		}
		batchRecords.Observe(float64(len(recs)))
		// 失败（数据库不可用等）时重试同一批，直到成功或停机；成功后才提交位移
		for {
			err := processBatch(context.WithoutCancel(ctx), db, recs)
			if err == nil {
				break
			}
			slog.Error("batch failed, retrying", "records", len(recs), "err", err)
			select {
			case <-ctx.Done():
				cl.AllowRebalance()
				return // 未提交位移：重启后重新消费（inbox 去重）
			case <-time.After(2 * time.Second):
			}
		}
		if err := cl.CommitRecords(context.WithoutCancel(ctx), recs...); err != nil {
			slog.Warn("commit offsets failed (records will be redelivered and deduplicated)", "err", err)
		}
		cl.AllowRebalance()
	}
}

type orderEvent struct {
	OrderID    string `json:"order_id"`
	TotalCents int64  `json:"total_cents"`
}

func header(r *kgo.Record, k string) string {
	return platform.KafkaHeaderCarrier{R: r}.Get(k)
}

// processBatch 在一个数据库事务中处理一批记录（批量提交，吞吐远高于逐条事务）。
func processBatch(ctx context.Context, db *pgxpool.Pool, recs []*kgo.Record) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	tx, err := db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	type result struct{ eventType, res string }
	results := make([]result, 0, len(recs))
	var lags []float64
	for _, r := range recs {
		eventType, id := header(r, "event-type"), header(r, "message-id")
		// consumer span：父节点为 order Kafka relay 的 producer span
		sctx := otel.GetTextMapPropagator().Extract(ctx, platform.KafkaHeaderCarrier{R: r})
		_, span := platform.Tracer().Start(sctx, "process "+eventType, trace.WithSpanKind(trace.SpanKindConsumer),
			trace.WithAttributes(attribute.String("messaging.system", "kafka"),
				attribute.String("messaging.destination.name", r.Topic),
				attribute.String("messaging.consumer.group.name", "analytics"),
				attribute.String("messaging.message.id", id),
				attribute.Int("messaging.destination.partition.id", int(r.Partition)),
				attribute.Int64("messaging.kafka.offset", r.Offset)))
		res, err := apply(ctx, tx, r, eventType, id)
		if err != nil && !errors.Is(err, errInvalid) {
			span.RecordError(err)
			span.SetStatus(codes.Error, err.Error())
			span.End()
			return err
		}
		if errors.Is(err, errInvalid) {
			slog.Warn("invalid event skipped", "partition", r.Partition, "offset", r.Offset, "message_id", id, "err", err)
			span.SetStatus(codes.Error, err.Error())
		}
		span.SetAttributes(attribute.String("simple.result", res))
		span.End()
		results = append(results, result{eventType, res})
		if ms, e := strconv.ParseInt(header(r, "created-at-ms"), 10, 64); e == nil && res == "applied" {
			lags = append(lags, time.Since(time.UnixMilli(ms)).Seconds())
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	for _, x := range results {
		consumed.WithLabelValues(x.eventType, x.res).Inc()
	}
	for _, l := range lags {
		lagSeconds.Observe(l)
	}
	return nil
}

var errInvalid = errors.New("invalid event")

func apply(ctx context.Context, tx pgx.Tx, r *kgo.Record, eventType, id string) (string, error) {
	var ev orderEvent
	// 校验放在写库之前：非法 UUID 若交给 ::uuid 转换会让整个事务失败，导致整批无限重试
	if _, perr := uuid.Parse(id); eventType == "" || perr != nil || json.Unmarshal(r.Value, &ev) != nil {
		return "invalid", errInvalid
	}
	// 去重：同一 event_id 只计一次。SAVEPOINT 语义不需要：ON CONFLICT 不会让事务失败
	tag, err := tx.Exec(ctx, `INSERT INTO analytics_svc.inbox (event_id, event_type, topic, kafka_partition, kafka_offset)
	                          VALUES ($1::uuid, $2, $3, $4, $5) ON CONFLICT DO NOTHING`,
		id, eventType, r.Topic, r.Partition, r.Offset)
	if err != nil {
		return "", err
	}
	if tag.RowsAffected() == 0 {
		return "duplicate", nil
	}
	_, err = tx.Exec(ctx, `
		INSERT INTO analytics_svc.order_events_daily AS d (day, event_type, events, amount_cents)
		VALUES (($1::timestamptz AT TIME ZONE 'UTC')::date, $2, 1, $3)
		ON CONFLICT (day, event_type) DO UPDATE
		   SET events = d.events + 1, amount_cents = d.amount_cents + EXCLUDED.amount_cents, updated_at = clock_timestamp()`,
		r.Timestamp, eventType, ev.TotalCents)
	if err != nil {
		return "", err
	}
	return "applied", nil
}
