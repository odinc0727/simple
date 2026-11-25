package platform

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/pprof"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// ReadinessCheck 是一个就绪检查项，例如 “数据库可 ping 通”。
type ReadinessCheck struct {
	Name  string
	Check func(ctx context.Context) error
}

// OpsServer 提供运维端点。业务 HTTP 路由也挂在同一个 Mux 上（Mux 字段）。
//
//	GET /healthz              存活探针：进程能响应即 200（K8S livenessProbe）
//	GET /readyz               就绪探针：所有依赖检查通过且未进入停机流程才 200（K8S readinessProbe）
//	GET /metrics              Prometheus 指标
//	GET /debug/pprof/         pprof 首页
//	GET /debug/pprof/goroutine?debug=2   所有 goroutine 的完整调用栈（Go 的“线程转储”）
//	GET /debug/pprof/profile?seconds=30  CPU profile
//
// K8S 探针文档：https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/
type OpsServer struct {
	Mux      *http.ServeMux
	checks   []ReadinessCheck
	draining atomic.Bool
}

// NewOpsServer 创建并注册运维路由。
func NewOpsServer(checks ...ReadinessCheck) *OpsServer {
	s := &OpsServer{Mux: http.NewServeMux(), checks: checks}
	s.Mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	s.Mux.HandleFunc("GET /readyz", s.readyz)
	s.Mux.Handle("GET /metrics", promhttp.Handler())
	// net/http/pprof 的处理器；显式注册，避免依赖 DefaultServeMux
	s.Mux.HandleFunc("/debug/pprof/", pprof.Index)
	s.Mux.HandleFunc("/debug/pprof/cmdline", pprof.Cmdline)
	s.Mux.HandleFunc("/debug/pprof/profile", pprof.Profile)
	s.Mux.HandleFunc("/debug/pprof/symbol", pprof.Symbol)
	s.Mux.HandleFunc("/debug/pprof/trace", pprof.Trace)
	return s
}

// StartDraining 让 /readyz 立即返回 503，负载均衡器 / K8S Service 会把本实例摘掉。
func (s *OpsServer) StartDraining() { s.draining.Store(true) }

func (s *OpsServer) readyz(w http.ResponseWriter, r *http.Request) {
	result := map[string]string{}
	status := http.StatusOK
	if s.draining.Load() {
		status = http.StatusServiceUnavailable
		result["shutdown"] = "draining"
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	for _, c := range s.checks {
		if err := c.Check(ctx); err != nil {
			status = http.StatusServiceUnavailable
			result[c.Name] = err.Error()
		} else {
			result[c.Name] = "ok"
		}
	}
	WriteJSON(w, status, result)
}

// WriteJSON 输出 JSON 响应。
func WriteJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
}

// NewHTTPServer 创建带有合理超时的 http.Server（防止慢客户端耗尽连接，即 Slowloris）。
// 文档：https://pkg.go.dev/net/http#Server
func NewHTTPServer(addr string, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           h,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      60 * time.Second, // pprof profile 默认 30s，留足余量
		IdleTimeout:       120 * time.Second,
	}
}
