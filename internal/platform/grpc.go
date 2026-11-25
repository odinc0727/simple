package platform

import (
	"context"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc"
	"google.golang.org/grpc"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/status"
)

// gRPC 指标（RED：Rate / Errors / Duration），按方法与状态码区分。
// 命名参考 Prometheus 规范：https://prometheus.io/docs/practices/naming/
var (
	grpcServerDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "grpc_server_handling_seconds",
		Help:    "gRPC 服务端处理耗时",
		Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5},
	}, []string{"method", "code"})
	grpcClientDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "grpc_client_handling_seconds",
		Help:    "gRPC 客户端调用耗时（含网络）",
		Buckets: []float64{.001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5},
	}, []string{"method", "code"})
)

// ServerOptions 返回服务端拦截器（指标）、OpenTelemetry StatsHandler（链路）与 keepalive 参数。
// keepalive：https://grpc.io/docs/guides/keepalive/
// otelgrpc：https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc
func ServerOptions() []grpc.ServerOption {
	return []grpc.ServerOption{
		grpc.StatsHandler(otelgrpc.NewServerHandler()),
		grpc.ChainUnaryInterceptor(func(ctx context.Context, req any, info *grpc.UnaryServerInfo, h grpc.UnaryHandler) (any, error) {
			start := time.Now()
			resp, err := h(ctx, req)
			grpcServerDuration.WithLabelValues(info.FullMethod, status.Code(err).String()).Observe(time.Since(start).Seconds())
			return resp, err
		}),
		grpc.KeepaliveParams(keepalive.ServerParameters{MaxConnectionIdle: 5 * time.Minute, Time: 30 * time.Second, Timeout: 10 * time.Second}),
		grpc.KeepaliveEnforcementPolicy(keepalive.EnforcementPolicy{MinTime: 10 * time.Second, PermitWithoutStream: true}),
	}
}

// ClientTracing 返回客户端 OpenTelemetry StatsHandler：创建 client span 并在 metadata 中注入 traceparent
// （bRPC 服务端目前不解析 traceparent，链路在 C++ 服务处只体现为一个 client span）。
func ClientTracing() grpc.DialOption {
	return grpc.WithStatsHandler(otelgrpc.NewClientHandler())
}

// ClientMetricsInterceptor 记录客户端调用耗时与状态码。
func ClientMetricsInterceptor(ctx context.Context, method string, req, reply any, cc *grpc.ClientConn, invoker grpc.UnaryInvoker, opts ...grpc.CallOption) error {
	start := time.Now()
	err := invoker(ctx, method, req, reply, cc, opts...)
	grpcClientDuration.WithLabelValues(method, status.Code(err).String()).Observe(time.Since(start).Seconds())
	return err
}

// DefaultServiceConfig 是 gRPC 客户端的服务配置：仅对 UNAVAILABLE 做有限重试（指数退避），
// 并启用 round_robin（配合 dns:/// 解析多实例；在 Istio 中由 sidecar 负载均衡）。
// 文档：https://grpc.io/docs/guides/retry/ ，https://github.com/grpc/grpc/blob/master/doc/service_config.md
const DefaultServiceConfig = `{
  "loadBalancingConfig": [{"round_robin":{}}],
  "methodConfig": [{
    "name": [{}],
    "retryPolicy": {
      "maxAttempts": 3,
      "initialBackoff": "0.05s",
      "maxBackoff": "0.5s",
      "backoffMultiplier": 2,
      "retryableStatusCodes": ["UNAVAILABLE"]
    }
  }]
}`
