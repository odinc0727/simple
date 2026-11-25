package platform

// 分布式追踪（OpenTelemetry Go SDK）
//
//   - SDK 入门：https://opentelemetry.io/docs/languages/go/getting-started/
//   - OTLP/gRPC 导出器（读取 OTEL_EXPORTER_OTLP_ENDPOINT 等标准环境变量）：
//     https://pkg.go.dev/go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc
//   - SDK 环境变量（OTEL_SDK_DISABLED / OTEL_TRACES_SAMPLER / OTEL_TRACES_SAMPLER_ARG）：
//     https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/
//   - 传播格式：W3C Trace Context（traceparent）+ Baggage：https://www.w3.org/TR/trace-context/
//
// 异步链路：traceparent 随 outbox 行的 headers 列落库，relay 发布到 RabbitMQ 消息头，
// 消费端从消息头提取并开启 consumer span —— 一条 trace 贯穿 “HTTP 下单 → 事务提交 → 异步投递 → 消费”。
// 消息系统语义约定：https://opentelemetry.io/docs/specs/semconv/messaging/messaging-spans/

import (
	"context"
	"log/slog"
	"os"
	"strings"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.40.0"
	"go.opentelemetry.io/otel/trace"
)

// InitTracing 初始化全局 TracerProvider 与传播器，返回停机时调用的 flush 函数。
// OTEL_SDK_DISABLED=true 时只设置传播器（仍透传 traceparent），不导出 span。
func InitTracing(ctx context.Context, service string) func(context.Context) error {
	otel.SetTextMapPropagator(propagation.NewCompositeTextMapPropagator(propagation.TraceContext{}, propagation.Baggage{}))
	if strings.EqualFold(os.Getenv("OTEL_SDK_DISABLED"), "true") {
		return func(context.Context) error { return nil }
	}
	// 端点为 http:// 时 otlptracegrpc 自动使用明文连接（集群内由 Istio mTLS 加密）
	exp, err := otlptracegrpc.New(ctx)
	if err != nil {
		slog.Warn("otel exporter init failed, tracing disabled", "err", err)
		return func(context.Context) error { return nil }
	}
	res, _ := resource.Merge(resource.Default(), resource.NewWithAttributes(semconv.SchemaURL,
		semconv.ServiceName(service), semconv.ServiceNamespace("simple")))
	tp := sdktrace.NewTracerProvider(
		// 批量导出：队列满时丢弃而不是阻塞业务（可用性优先）
		sdktrace.WithBatcher(exp, sdktrace.WithBatchTimeout(2*time.Second), sdktrace.WithMaxQueueSize(8192)),
		sdktrace.WithResource(res),
		// 采样器默认 ParentBased(AlwaysOn)，可用 OTEL_TRACES_SAMPLER=parentbased_traceidratio + _ARG=0.1 调整
	)
	otel.SetTracerProvider(tp)
	return tp.Shutdown
}

// FlushTracing 包装 InitTracing 的返回值，作为 App.Cleanup 的最后一步：最多等待 5s 导出剩余 span。
func FlushTracing(shutdown func(context.Context) error) func() {
	return func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = shutdown(ctx)
	}
}

// Tracer 返回本仓库统一命名的 tracer。
func Tracer() trace.Tracer { return otel.Tracer("simple/internal/platform") }

// ---------------------------------------------------------------------------
// 传播载体：map[string]string（outbox headers 列）与 amqp.Table（消息头）
// ---------------------------------------------------------------------------

// InjectMap 把当前 ctx 的 trace 上下文写入 map（用于 outbox.headers jsonb）。
func InjectMap(ctx context.Context, m map[string]string) map[string]string {
	if m == nil {
		m = map[string]string{}
	}
	otel.GetTextMapPropagator().Inject(ctx, propagation.MapCarrier(m))
	return m
}

// ExtractMap 从 map 恢复 trace 上下文（relay 发布时作为 producer span 的父节点）。
func ExtractMap(ctx context.Context, m map[string]string) context.Context {
	return otel.GetTextMapPropagator().Extract(ctx, propagation.MapCarrier(m))
}

// AMQPCarrier 适配 amqp.Table 为 TextMapCarrier。
type AMQPCarrier amqp.Table

func (c AMQPCarrier) Get(k string) string {
	if v, ok := c[k].(string); ok {
		return v
	}
	return ""
}
func (c AMQPCarrier) Set(k, v string) { c[k] = v }
func (c AMQPCarrier) Keys() []string {
	ks := make([]string, 0, len(c))
	for k := range c {
		ks = append(ks, k)
	}
	return ks
}

// ---------------------------------------------------------------------------
// slog：在带 span 的 ctx 下打日志时自动附加 trace_id / span_id（日志 ↔ 链路关联，Grafana 一键跳转）
// 需使用 slog.InfoContext(ctx, ...) 等 *Context 方法。
// ---------------------------------------------------------------------------

type traceHandler struct{ slog.Handler }

func (h traceHandler) Handle(ctx context.Context, r slog.Record) error {
	if sc := trace.SpanContextFromContext(ctx); sc.IsValid() {
		r.AddAttrs(slog.String("trace_id", sc.TraceID().String()), slog.String("span_id", sc.SpanID().String()))
	}
	return h.Handler.Handle(ctx, r)
}
func (h traceHandler) WithAttrs(as []slog.Attr) slog.Handler {
	return traceHandler{h.Handler.WithAttrs(as)}
}
func (h traceHandler) WithGroup(n string) slog.Handler { return traceHandler{h.Handler.WithGroup(n)} }
