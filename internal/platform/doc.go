// Package platform 是 Go 服务（order、inventory）共享的“基础设施层”：
//
//   - 日志：log/slog JSON 输出到 stdout（https://pkg.go.dev/log/slog）
//   - 运维 HTTP：/healthz、/readyz、/metrics、/debug/pprof/*（https://pkg.go.dev/net/http/pprof）
//   - 优雅停机：signal.NotifyContext + 分阶段关闭（https://pkg.go.dev/os/signal#NotifyContext）
//   - PostgreSQL 连接池：pgx v5 pgxpool（https://pkg.go.dev/github.com/jackc/pgx/v5/pgxpool）
//   - RabbitMQ：amqp091-go，带重连与拓扑声明（https://pkg.go.dev/github.com/rabbitmq/amqp091-go）
//   - gRPC：服务端/客户端 Prometheus 拦截器 + 标准健康检查协议
//     （https://grpc.io/docs/guides/health-checking/）
//
// 设计原则：可用性优先 —— 所有外部依赖都有超时、启动期重试、就绪探针，
// 收到 SIGTERM 后先摘流量（/readyz 返回 503）再关闭。
package platform
