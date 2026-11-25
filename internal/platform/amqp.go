package platform

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

// RabbitMQ 拓扑约定（所有服务共用）：
//
//	交换机 simple.events      topic，业务事件，routing key = 事件类型（如 order.created）
//	交换机 simple.events.dlx  topic，死信交换机
//	队列   <consumer>.<name>   quorum 队列，x-delivery-limit=5，超过次数后死信到 DLX
//	队列   <queue>.dlq          死信队列，人工排查 / 重放
//
// 文档：
//
//	AMQP 0-9-1 模型：https://www.rabbitmq.com/tutorials/amqp-concepts
//	Quorum 队列：     https://www.rabbitmq.com/docs/quorum-queues
//	投递次数上限：    https://www.rabbitmq.com/docs/quorum-queues#poison-message-handling
//	死信：            https://www.rabbitmq.com/docs/dlx
//	Publisher confirms：https://www.rabbitmq.com/docs/confirms#publisher-confirms
const (
	EventsExchange = "simple.events"
	DLXExchange    = "simple.events.dlx"
)

// Broker 管理到 RabbitMQ 的单个连接，断线后按需重连（并发安全）。
type Broker struct {
	url  string
	name string

	mu   sync.Mutex
	conn *amqp.Connection
}

// NewBroker 创建 Broker 并在启动阶段重试直到连上 RabbitMQ。
// name 会作为 connection_name 出现在 RabbitMQ 管理界面中。
func NewBroker(ctx context.Context, url, name string) (*Broker, error) {
	b := &Broker{url: url, name: name}
	err := Retry(ctx, "rabbitmq", 30, func(context.Context) error {
		_, err := b.connection()
		return err
	})
	return b, err
}

func (b *Broker) connection() (*amqp.Connection, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.conn != nil && !b.conn.IsClosed() {
		return b.conn, nil
	}
	cfg := amqp.Config{
		Heartbeat:  10 * time.Second,
		Properties: amqp.Table{"connection_name": b.name},
		Dial:       amqp.DefaultDial(5 * time.Second),
	}
	conn, err := amqp.DialConfig(b.url, cfg)
	if err != nil {
		return nil, err
	}
	b.conn = conn
	return conn, nil
}

// Channel 打开一个新的 AMQP channel（必要时先重连）。
func (b *Broker) Channel() (*amqp.Channel, error) {
	conn, err := b.connection()
	if err != nil {
		return nil, err
	}
	return conn.Channel()
}

// Healthy 用于就绪探针。
func (b *Broker) Healthy(context.Context) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.conn == nil || b.conn.IsClosed() {
		return errors.New("rabbitmq connection closed")
	}
	return nil
}

// Close 关闭连接。
func (b *Broker) Close() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.conn != nil {
		_ = b.conn.Close()
	}
}

// DeclareExchanges 声明业务交换机与死信交换机（幂等）。
func DeclareExchanges(ch *amqp.Channel) error {
	if err := ch.ExchangeDeclare(EventsExchange, "topic", true, false, false, false, nil); err != nil {
		return fmt.Errorf("declare %s: %w", EventsExchange, err)
	}
	if err := ch.ExchangeDeclare(DLXExchange, "topic", true, false, false, false, nil); err != nil {
		return fmt.Errorf("declare %s: %w", DLXExchange, err)
	}
	return nil
}

// DeclareConsumerQueue 声明 quorum 队列 + 对应死信队列，并绑定 routing keys（幂等）。
func DeclareConsumerQueue(ch *amqp.Channel, queue string, keys []string) error {
	if err := DeclareExchanges(ch); err != nil {
		return err
	}
	args := amqp.Table{
		"x-queue-type":           "quorum",
		"x-delivery-limit":       int32(5),
		"x-dead-letter-exchange": DLXExchange,
	}
	if _, err := ch.QueueDeclare(queue, true, false, false, false, args); err != nil {
		return fmt.Errorf("declare queue %s: %w", queue, err)
	}
	dlq := queue + ".dlq"
	if _, err := ch.QueueDeclare(dlq, true, false, false, false, amqp.Table{"x-queue-type": "quorum"}); err != nil {
		return fmt.Errorf("declare queue %s: %w", dlq, err)
	}
	for _, k := range keys {
		if err := ch.QueueBind(queue, k, EventsExchange, false, nil); err != nil {
			return err
		}
		if err := ch.QueueBind(dlq, k, DLXExchange, false, nil); err != nil {
			return err
		}
	}
	return nil
}

// Handler 处理一条消息。返回 nil → ack；返回错误 → nack(requeue=true)，
// 由 quorum 队列的 x-delivery-limit 控制最多重投 5 次，之后进入死信队列。
type Handler func(ctx context.Context, d amqp.Delivery) error

// Consume 持续消费队列直到 ctx 取消；连接 / channel 断开时自动以退避方式重建。
// prefetch 控制未确认消息上限（背压），workers 为并发处理协程数。
// ctx 取消后：停止拉取新消息，等待在途消息处理完（优雅停机）再返回。
func (b *Broker) Consume(ctx context.Context, queue string, keys []string, prefetch, workers int, h Handler) {
	backoff := time.Second
	for ctx.Err() == nil {
		err := b.consumeOnce(ctx, queue, keys, prefetch, workers, h)
		if ctx.Err() != nil {
			return
		}
		slog.Error("consumer stopped, reconnecting", "queue", queue, "err", err, "backoff", backoff)
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, 15*time.Second)
	}
}

func (b *Broker) consumeOnce(ctx context.Context, queue string, keys []string, prefetch, workers int, h Handler) error {
	ch, err := b.Channel()
	if err != nil {
		return err
	}
	defer ch.Close()
	if err := DeclareConsumerQueue(ch, queue, keys); err != nil {
		return err
	}
	if err := ch.Qos(prefetch, 0, false); err != nil {
		return err
	}
	tag := fmt.Sprintf("%s-%d", b.name, time.Now().UnixNano())
	deliveries, err := ch.ConsumeWithContext(ctx, queue, tag, false, false, false, false, nil)
	if err != nil {
		return err
	}
	slog.Info("consuming", "queue", queue, "prefetch", prefetch, "workers", workers)

	var wg sync.WaitGroup
	for range workers {
		wg.Go(func() { // sync.WaitGroup.Go：Go 1.25 起提供
			for d := range deliveries {
				// 处理使用独立超时，不直接继承 ctx：停机时允许在途消息处理完成
				hctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
				// 从消息头提取上游 traceparent，开启 consumer span（链路跨越 MQ 继续）
				hctx = otel.GetTextMapPropagator().Extract(hctx, AMQPCarrier(d.Headers))
				eventType := d.Type
				if eventType == "" {
					eventType = d.RoutingKey
				}
				hctx, span := Tracer().Start(hctx, "process "+eventType, trace.WithSpanKind(trace.SpanKindConsumer),
					trace.WithAttributes(
						attribute.String("messaging.system", "rabbitmq"),
						attribute.String("messaging.operation.type", "process"),
						attribute.String("messaging.destination.name", queue),
						attribute.String("messaging.message.id", d.MessageId),
						attribute.Int("messaging.rabbitmq.redelivered", boolToInt(d.Redelivered)),
					))
				err := h(hctx, d)
				if err != nil {
					span.RecordError(err)
					span.SetStatus(codes.Error, err.Error())
				}
				span.End()
				cancel()
				if err != nil {
					slog.Warn("handler failed, nack for redelivery", "queue", queue, "message_id", d.MessageId, "err", err)
					_ = d.Nack(false, true)
					continue
				}
				_ = d.Ack(false)
			}
		})
	}
	closed := ch.NotifyClose(make(chan *amqp.Error, 1))
	select {
	case <-ctx.Done():
		_ = ch.Cancel(tag, false) // 停止投递，deliveries 将被关闭
		wg.Wait()
		return nil
	case e := <-closed:
		wg.Wait()
		return fmt.Errorf("channel closed: %v", e)
	}
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
