package platform

import (
	"log/slog"
	"os"
	"strings"
)

// NewLogger 创建 JSON 结构化日志，并设为 slog 默认 logger。
// 每条日志带 service 字段；级别由环境变量 LOG_LEVEL（debug/info/warn/error）控制。
// Loki 采集 stdout 后可直接按 JSON 字段查询：https://grafana.com/docs/loki/latest/query/log_queries/#json
func NewLogger(service string) *slog.Logger {
	var level slog.Level
	switch strings.ToLower(os.Getenv("LOG_LEVEL")) {
	case "debug":
		level = slog.LevelDebug
	case "warn":
		level = slog.LevelWarn
	case "error":
		level = slog.LevelError
	default:
		level = slog.LevelInfo
	}
	h := slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level, AddSource: level == slog.LevelDebug})
	l := slog.New(traceHandler{h}).With("service", service) // traceHandler：附加 trace_id/span_id（见 trace.go）
	slog.SetDefault(l)
	return l
}

// Env 读取环境变量，空值时返回默认值。
func Env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
