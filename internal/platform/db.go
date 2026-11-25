package platform

import (
	"context"
	"fmt"
	"log/slog"
	"time"

	"github.com/exaring/otelpgx"
	"github.com/jackc/pgx/v5/pgxpool"
)

// NewPool 创建 pgx 连接池，并在启动阶段带退避重试直到数据库可用（容器编排中依赖可能晚于本服务就绪）。
//
// dsn 示例：postgres://order_svc:<密码>@postgres:5432/simple?pool_max_conns=20&application_name=order
// 密码由 scripts/gen-secrets.py 生成（compose：deploy/compose/.env；K8S：Secret simple-secrets），
// 代码里的默认 DSN 不含密码——未注入密码时连接直接认证失败，而不是悄悄用一个公开的开发密码。
// 连接串参数：https://pkg.go.dev/github.com/jackc/pgx/v5/pgxpool#ParseConfig
// application_name 会出现在 pg_stat_activity 中，便于定位慢 SQL 来源。
func NewPool(ctx context.Context, dsn string) (*pgxpool.Pool, error) {
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, fmt.Errorf("parse dsn: %w", err)
	}
	cfg.MaxConnLifetime = 30 * time.Minute
	cfg.MaxConnIdleTime = 5 * time.Minute
	cfg.HealthCheckPeriod = 15 * time.Second
	// 每条连接设置语句超时：任何 SQL 最多 5s，防止慢查询拖垮连接池
	cfg.ConnConfig.RuntimeParams["statement_timeout"] = "5000"
	cfg.ConnConfig.RuntimeParams["lock_timeout"] = "2000"
	// 每条 SQL 生成一个 span（db.query.text 含参数占位符，不含参数值）：https://github.com/exaring/otelpgx
	cfg.ConnConfig.Tracer = otelpgx.NewTracer(otelpgx.WithIncludeQueryParameters())

	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, err
	}
	err = Retry(ctx, "postgres", 30, func(ctx context.Context) error {
		pctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		return pool.Ping(pctx)
	})
	if err != nil {
		pool.Close()
		return nil, err
	}
	return pool, nil
}

// Retry 以指数退避（上限 5s）重试 fn，最多 attempts 次。ctx 取消时立即返回。
func Retry(ctx context.Context, what string, attempts int, fn func(context.Context) error) error {
	backoff := 200 * time.Millisecond
	var err error
	for i := 1; i <= attempts; i++ {
		if err = fn(ctx); err == nil {
			return nil
		}
		slog.Warn("dependency not ready, retrying", "dependency", what, "attempt", i, "err", err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, 5*time.Second)
	}
	return fmt.Errorf("%s not ready after %d attempts: %w", what, attempts, err)
}
