package platform

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"google.golang.org/grpc"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
)

// App 统一管理一个服务的 HTTP（运维+业务）、gRPC 与后台任务的启动与优雅停机。
//
// 停机顺序（收到 SIGTERM / SIGINT 后）：
//  1. /readyz 返回 503、gRPC 健康状态置为 NOT_SERVING —— 让上游摘流量
//  2. 等待 DrainDelay（默认 3s），给负载均衡 / Istio 时间感知
//  3. gRPC GracefulStop（等待在途 RPC），HTTP Shutdown（等待在途请求）
//  4. 取消后台任务 context，等待消费者 / relay 处理完在途消息
//  5. 调用 Cleanup（关闭 DB 连接池、MQ 连接）
//
// 总时长受 SHUTDOWN_TIMEOUT 约束，应小于 K8S terminationGracePeriodSeconds / compose stop_grace_period。
// 参考：https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/
type App struct {
	Name       string
	Ops        *OpsServer
	HTTPAddr   string
	GRPCAddr   string
	GRPC       *grpc.Server
	Health     *health.Server
	Workers    []func(ctx context.Context) // 后台任务，ctx 取消即应退出
	Cleanup    []func()
	DrainDelay time.Duration
}

// Run 启动所有组件并阻塞，直到收到停止信号且优雅停机完成。
func (a *App) Run() error {
	sigCtx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	errCh := make(chan error, 2)
	// otelhttp：为入站 HTTP 请求创建 server span 并提取 traceparent；探针 / 指标 / pprof 不追踪
	//   https://pkg.go.dev/go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp
	traced := otelhttp.NewHandler(a.Ops.Mux, "http",
		otelhttp.WithFilter(func(r *http.Request) bool {
			p := r.URL.Path
			return p != "/healthz" && p != "/readyz" && p != "/metrics" && !strings.HasPrefix(p, "/debug/")
		}),
		otelhttp.WithSpanNameFormatter(func(_ string, r *http.Request) string { return r.Method + " " + r.Pattern }),
	)
	httpSrv := NewHTTPServer(a.HTTPAddr, traced)
	go func() {
		slog.Info("http listening", "addr", a.HTTPAddr)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	if a.GRPC != nil {
		if a.Health == nil {
			a.Health = health.NewServer()
		}
		healthpb.RegisterHealthServer(a.GRPC, a.Health)
		lis, err := net.Listen("tcp", a.GRPCAddr)
		if err != nil {
			return err
		}
		go func() {
			slog.Info("grpc listening", "addr", a.GRPCAddr)
			if err := a.GRPC.Serve(lis); err != nil {
				errCh <- err
			}
		}()
	}

	workerCtx, cancelWorkers := context.WithCancel(context.Background())
	var wg sync.WaitGroup
	for _, w := range a.Workers {
		wg.Go(func() { w(workerCtx) })
	}

	var runErr error
	select {
	case <-sigCtx.Done():
		slog.Info("shutdown signal received")
	case runErr = <-errCh:
		slog.Error("server failed", "err", runErr)
	}

	timeout, _ := time.ParseDuration(Env("SHUTDOWN_TIMEOUT", "20s"))
	deadline, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	// 1) 摘流量
	a.Ops.StartDraining()
	if a.Health != nil {
		a.Health.Shutdown()
	}
	drain := a.DrainDelay
	if drain == 0 {
		drain = 3 * time.Second
	}
	select {
	case <-time.After(drain):
	case <-deadline.Done():
	}

	// 2) 停止接收新请求，等待在途请求
	if a.GRPC != nil {
		done := make(chan struct{})
		go func() { a.GRPC.GracefulStop(); close(done) }()
		select {
		case <-done:
		case <-deadline.Done():
			a.GRPC.Stop()
		}
	}
	_ = httpSrv.Shutdown(deadline)

	// 3) 停后台任务并等待
	cancelWorkers()
	waitDone := make(chan struct{})
	go func() { wg.Wait(); close(waitDone) }()
	select {
	case <-waitDone:
	case <-deadline.Done():
		slog.Warn("workers did not stop before deadline")
	}

	// 4) 释放资源
	for _, c := range a.Cleanup {
		c()
	}
	slog.Info("shutdown complete")
	return runErr
}
