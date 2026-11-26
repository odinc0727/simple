// inventory —— 库存服务（Go）
//
// 职责：
//   - gRPC InventoryService：Reserve（按最近仓库预占）、Release（补偿释放）、GetStock
//   - 消费 RabbitMQ 事件 order.created → 确认预占；order.cancelled → 释放预占（Inbox 幂等）
//   - 后台任务：定期释放过期预占（CALL inventory_svc.release_expired_reservations），写 ops.jobs
//
// 端口：
//
//	:8080 HTTP  /healthz /readyz /metrics /debug/pprof/*
//	:9090 gRPC  simple.inventory.v1.InventoryService + grpc.health.v1.Health
//
// 环境变量：DATABASE_URL、AMQP_URL、HTTP_ADDR、GRPC_ADDR、EXPIRY_INTERVAL、LOG_LEVEL、SHUTDOWN_TIMEOUT
//
// 并发正确性由数据库保证：reserve_stock 对库存行 FOR UPDATE 加锁并按 product_id 排序避免死锁，
// CHECK (reserved <= on_hand) 兜底防超卖（见 db/migrations/0004_inventory.sql）。
//
// 参考：
//   gRPC Go https://grpc.io/docs/languages/go/
//   gRPC 健康检查协议 https://grpc.io/docs/guides/health-checking/
//   SELECT … FOR UPDATE https://www.postgresql.org/docs/current/sql-select.html#SQL-FOR-UPDATE-SHARE
package main

import (
	"context"
	"log/slog"
	"os"
	"time"

	"google.golang.org/grpc"

	inventoryv1 "simple/gen/go/simple/inventory/v1"
	"simple/internal/platform"
)

func main() {
	log := platform.NewLogger("inventory")
	ctx := context.Background()
	// OpenTelemetry：在创建连接池 / gRPC 客户端之前初始化（OTEL_EXPORTER_OTLP_ENDPOINT 指向 Collector）
	shutdownTracing := platform.InitTracing(ctx, "inventory")

	pool, err := platform.NewPool(ctx, platform.Env("DATABASE_URL",
		"postgres://inventory_svc@postgres:5432/simple?application_name=inventory&pool_max_conns=30"))
	if err != nil {
		log.Error("postgres unavailable", "err", err)
		os.Exit(1)
	}
	broker, err := platform.NewBroker(ctx, platform.Env("AMQP_URL", "amqp://simple@rabbitmq:5672/"), "inventory")
	if err != nil {
		log.Error("rabbitmq unavailable", "err", err)
		os.Exit(1)
	}

	svc := &inventoryServer{db: pool}
	grpcSrv := grpc.NewServer(platform.ServerOptions()...)
	inventoryv1.RegisterInventoryServiceServer(grpcSrv, svc)

	ops := platform.NewOpsServer(
		platform.ReadinessCheck{Name: "postgres", Check: pool.Ping},
		platform.ReadinessCheck{Name: "rabbitmq", Check: broker.Healthy},
	)

	expiryEvery, _ := time.ParseDuration(platform.Env("EXPIRY_INTERVAL", "30s"))
	consumer := &orderEventConsumer{db: pool}

	app := &platform.App{
		Name:     "inventory",
		Ops:      ops,
		HTTPAddr: platform.Env("HTTP_ADDR", ":8080"),
		GRPCAddr: platform.Env("GRPC_ADDR", ":9090"),
		GRPC:     grpcSrv,
		Workers: []func(context.Context){
			func(ctx context.Context) {
				broker.Consume(ctx, "inventory.order-events", []string{"order.created", "order.cancelled"}, 64, 8, consumer.Handle)
			},
			func(ctx context.Context) { runExpiryJob(ctx, pool, expiryEvery) },
		},
		Cleanup: []func(){broker.Close, pool.Close, platform.FlushTracing(shutdownTracing)},
	}
	if err := app.Run(); err != nil {
		slog.Error("exited with error", "err", err)
		os.Exit(1)
	}
}
