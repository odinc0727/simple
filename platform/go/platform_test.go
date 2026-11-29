// platform 包的单元测试（纯函数与适配器，不依赖 PostgreSQL / RabbitMQ / Kafka）。
//
//	go test ./internal/...            （或 scripts/ci/unit.sh 在 golang 容器内运行）
//
// 测试写法：表驱动 + 子测试，https://go.dev/wiki/TableDrivenTests ；HTTP 处理器用 net/http/httptest。
package platform

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
	"github.com/twmb/franz-go/pkg/kgo"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"
)

func TestKafkaBrokers(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want []string
	}{
		{"", nil},     // 空 = 未启用 Kafka（order 据此决定是否启动 Kafka relay）
		{" , ,", nil}, // 只有分隔符与空白
		{"kafka:9092", []string{"kafka:9092"}},
		{" a:1 , b:2,,c:3 ", []string{"a:1", "b:2", "c:3"}},
	} {
		t.Run(tc.in, func(t *testing.T) {
			if got := KafkaBrokers(tc.in); !slices.Equal(got, tc.want) {
				t.Fatalf("KafkaBrokers(%q) = %q, want %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestEnv(t *testing.T) {
	t.Setenv("SIMPLE_TEST_SET", "v")
	t.Setenv("SIMPLE_TEST_EMPTY", "") // 空值视为未设置，回落默认值（与 C 服务 env_or 行为一致）
	if got := Env("SIMPLE_TEST_SET", "d"); got != "v" {
		t.Errorf("set: got %q", got)
	}
	if got := Env("SIMPLE_TEST_EMPTY", "d"); got != "d" {
		t.Errorf("empty: got %q", got)
	}
	if got := Env("SIMPLE_TEST_UNSET_XYZ", "d"); got != "d" {
		t.Errorf("unset: got %q", got)
	}
}

func TestRetry(t *testing.T) {
	t.Run("succeeds after transient failures", func(t *testing.T) {
		calls := 0
		err := Retry(context.Background(), "dep", 5, func(context.Context) error {
			if calls++; calls < 3 {
				return errors.New("not yet")
			}
			return nil
		})
		if err != nil || calls != 3 {
			t.Fatalf("err=%v calls=%d, want nil/3", err, calls)
		}
	})
	t.Run("wraps the last error when attempts are exhausted", func(t *testing.T) {
		sentinel := errors.New("down")
		err := Retry(context.Background(), "dep", 2, func(context.Context) error { return sentinel })
		if !errors.Is(err, sentinel) {
			t.Fatalf("err=%v, want wrapping %v", err, sentinel)
		}
	})
	t.Run("returns promptly when the context is cancelled", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		start := time.Now()
		err := Retry(ctx, "dep", 10, func(context.Context) error { return errors.New("down") })
		if !errors.Is(err, context.Canceled) || time.Since(start) > time.Second {
			t.Fatalf("err=%v after %v, want context.Canceled quickly", err, time.Since(start))
		}
	})
}

func TestKafkaHeaderCarrier(t *testing.T) {
	r := &kgo.Record{}
	c := KafkaHeaderCarrier{R: r}
	c.Set("traceparent", "a")
	c.Set("traceparent", "b") // 覆盖而不是追加：重复的 traceparent 头会让下游解析出错误的父 span
	c.Set("tracestate", "x=1")
	if len(r.Headers) != 2 || c.Get("traceparent") != "b" || c.Get("missing") != "" {
		t.Fatalf("headers=%v", r.Headers)
	}
	if got := c.Keys(); !slices.Equal(got, []string{"traceparent", "tracestate"}) {
		t.Fatalf("keys=%v", got)
	}
}

// W3C traceparent 经 outbox（map）→ AMQP 头往返后，trace_id / span_id 不变——这是跨服务链路能串起来的前提。
func TestTraceContextRoundTrip(t *testing.T) {
	prev := otel.GetTextMapPropagator()
	otel.SetTextMapPropagator(propagation.TraceContext{})
	t.Cleanup(func() { otel.SetTextMapPropagator(prev) })

	tid, _ := trace.TraceIDFromHex("4bf92f3577b34da6a3ce929d0e0e4736")
	sid, _ := trace.SpanIDFromHex("00f067aa0ba902b7")
	parent := trace.ContextWithSpanContext(context.Background(), trace.NewSpanContext(trace.SpanContextConfig{
		TraceID: tid, SpanID: sid, TraceFlags: trace.FlagsSampled, Remote: true,
	}))

	m := InjectMap(parent, nil)
	if m["traceparent"] != "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" {
		t.Fatalf("traceparent=%q", m["traceparent"])
	}
	table := amqp.Table{}
	otel.GetTextMapPropagator().Inject(ExtractMap(context.Background(), m), AMQPCarrier(table))
	got := trace.SpanContextFromContext(otel.GetTextMapPropagator().Extract(context.Background(), AMQPCarrier(table)))
	if got.TraceID() != tid || got.SpanID() != sid || !got.IsSampled() {
		t.Fatalf("round trip lost context: %v", got)
	}
	if AMQPCarrier(amqp.Table{"traceparent": 42}).Get("traceparent") != "" {
		t.Fatal("non-string AMQP header must be ignored")
	}
}

func TestReadyz(t *testing.T) {
	failing := false
	s := NewOpsServer(ReadinessCheck{Name: "postgres", Check: func(context.Context) error {
		if failing {
			return errors.New("connection refused")
		}
		return nil
	}})
	probe := func() (int, map[string]string) {
		rec := httptest.NewRecorder()
		s.Mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
		var body map[string]string
		_ = json.Unmarshal(rec.Body.Bytes(), &body)
		return rec.Code, body
	}
	if code, body := probe(); code != http.StatusOK || body["postgres"] != "ok" {
		t.Fatalf("healthy: %d %v", code, body)
	}
	failing = true
	if code, body := probe(); code != http.StatusServiceUnavailable || body["postgres"] != "connection refused" {
		t.Fatalf("dependency down: %d %v", code, body)
	}
	failing = false
	s.StartDraining() // SIGTERM 后先摘流量：即使依赖都正常也返回 503
	if code, body := probe(); code != http.StatusServiceUnavailable || body["shutdown"] != "draining" {
		t.Fatalf("draining: %d %v", code, body)
	}
	rec := httptest.NewRecorder()
	s.Mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if rec.Code != http.StatusOK { // 存活探针不受停机流程影响，避免 K8S 在优雅停机期间重启容器
		t.Fatalf("healthz while draining: %d", rec.Code)
	}
}
