// order —— 订单服务（Go）
//
// 职责：
//   - 下单（gRPC simple.order.v1.OrderService/PlaceOrder 与 HTTP POST /v1/orders 两种入口，逻辑相同）
//     1. 读商品原价（catalog.products）
//     2. 调 pricing（C++ bRPC，经 gRPC 协议）计价；失败 → 降级为原价（pricing_degraded=true）
//     2b. 调 risk（C++ bRPC）风控；REJECT → PERMISSION_DENIED / HTTP 403；风控不可用 → fail-open 放行并打点
//     3. 调 inventory（Go gRPC）按最近仓库预占库存；库存不足 → FAILED_PRECONDITION / HTTP 409
//     4. 调存储函数 order_svc.place_order 在一个事务内写 订单 + 明细 + outbox(order.created)
//     5. 第 4 步失败 → 补偿：调用 inventory.Release 释放预占（预占自带 TTL 作为最终兜底）
//   - Outbox relay：把 order_svc.outbox 中的事件可靠投递到 RabbitMQ（publisher confirms）
//   - Kafka relay（M8，可选）：同一 outbox 再投递一份到 Kafka 主题 simple.order-events（分析 / CDC 旁路）
//   - 运维任务：定期归档已投递的 outbox 行（CALL ops.archive_published_outbox_v2）
//   - 保留策略：定期 CALL ops.run_retention（payment outbox 归档、inbox / ops.jobs 清理、归档分区增删，见 retention.go）
//   - 消费 payment.succeeded / payment.failed（来自 C 语言 payment-adapter），推进订单 paid / cancelled
//
// 端口：
//
//	:8080 HTTP  POST /v1/orders、GET /v1/orders/{id}、GET /debug/outbox
//	            /healthz /readyz /metrics /debug/pprof/*
//	:9090 gRPC  simple.order.v1.OrderService + grpc.health.v1.Health
//
// 环境变量：DATABASE_URL、AMQP_URL、INVENTORY_ADDR、PRICING_ADDR、PRICING_TIMEOUT、INVENTORY_TIMEOUT、
//
//	RISK_ADDR、RISK_TIMEOUT、HTTP_ADDR、GRPC_ADDR、RELAY_INTERVAL、RELAY_BATCH、LOG_LEVEL、SHUTDOWN_TIMEOUT、
//	KAFKA_BROKERS（逗号分隔；为空则不启用 Kafka 旁路）
package main

import (
	"context"
	"log/slog"
	"os"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"

	inventoryv1 "simple/gen/go/simple/inventory/v1"
	orderv1 "simple/gen/go/simple/order/v1"
	pricingv1 "simple/gen/go/simple/pricing/v1"
	riskv1 "simple/gen/go/simple/risk/v1"
	"simple/internal/platform"
)

func main() {
	log := platform.NewLogger("order")
	ctx := context.Background()
	// OpenTelemetry：在创建连接池 / gRPC 客户端之前初始化（OTEL_EXPORTER_OTLP_ENDPOINT 指向 Collector）
	shutdownTracing := platform.InitTracing(ctx, "order")

	pool, err := platform.NewPool(ctx, platform.Env("DATABASE_URL",
		"postgres://order_svc@postgres:5432/simple?application_name=order&pool_max_conns=40"))
	if err != nil {
		log.Error("postgres unavailable", "err", err)
		os.Exit(1)
	}
	broker, err := platform.NewBroker(ctx, platform.Env("AMQP_URL", "amqp://simple@rabbitmq:5672/"), "order")
	if err != nil {
		log.Error("rabbitmq unavailable", "err", err)
		os.Exit(1)
	}

	// gRPC 客户端：grpc.NewClient 是惰性连接（不阻塞启动），下游暂不可用时由重试策略与超时兜底。
	// 文档：https://pkg.go.dev/google.golang.org/grpc#NewClient
	dialOpts := []grpc.DialOption{
		platform.ClientTracing(),                                 // OTel client span + traceparent 注入
		grpc.WithTransportCredentials(insecure.NewCredentials()), // 集群内 mTLS 由 Istio sidecar 负责
		grpc.WithDefaultServiceConfig(platform.DefaultServiceConfig),
		grpc.WithChainUnaryInterceptor(platform.ClientMetricsInterceptor),
	}
	invConn, err := grpc.NewClient(platform.Env("INVENTORY_ADDR", "dns:///inventory:9090"), dialOpts...)
	if err != nil {
		log.Error("bad inventory address", "err", err)
		os.Exit(1)
	}
	priceConn, err := grpc.NewClient(platform.Env("PRICING_ADDR", "dns:///pricing:8001"), dialOpts...)
	if err != nil {
		log.Error("bad pricing address", "err", err)
		os.Exit(1)
	}

	riskConn, err := grpc.NewClient(platform.Env("RISK_ADDR", "dns:///risk:8003"), dialOpts...)
	if err != nil {
		log.Error("bad risk address", "err", err)
		os.Exit(1)
	}

	pricingTimeout, _ := time.ParseDuration(platform.Env("PRICING_TIMEOUT", "300ms"))
	riskTimeout, _ := time.ParseDuration(platform.Env("RISK_TIMEOUT", "150ms"))
	inventoryTimeout, _ := time.ParseDuration(platform.Env("INVENTORY_TIMEOUT", "2s"))
	svc := &orderService{
		db:               pool,
		inventory:        inventoryv1.NewInventoryServiceClient(invConn),
		pricing:          pricingv1.NewPricingServiceClient(priceConn),
		risk:             riskv1.NewRiskServiceClient(riskConn),
		pricingTimeout:   pricingTimeout,
		riskTimeout:      riskTimeout,
		inventoryTimeout: inventoryTimeout,
	}
	// Redis Cluster（可选）：REDIS_ADDRS 为空则不启用。不参与 /readyz —— Redis 故障只是失去快速路径，不影响下单。
	if rdb := platform.NewRedisCluster(platform.Env("REDIS_ADDRS", ""), os.Getenv("REDIS_PASSWORD"), "order"); rdb != nil {
		svc.idem = &idemCache{rdb: rdb, ttl: 24 * time.Hour, breaker: platform.NewRedisBreaker(2 * time.Second)}
		defer func() { _ = rdb.Close() }()
		log.Info("redis idempotency fast path enabled")
	}

	grpcSrv := grpc.NewServer(platform.ServerOptions()...)
	orderv1.RegisterOrderServiceServer(grpcSrv, &grpcHandler{svc: svc})

	ops := platform.NewOpsServer(
		platform.ReadinessCheck{Name: "postgres", Check: pool.Ping},
		platform.ReadinessCheck{Name: "rabbitmq", Check: broker.Healthy},
	)
	relayEvery, _ := time.ParseDuration(platform.Env("RELAY_INTERVAL", "200ms"))
	relay := &outboxRelay{db: pool, broker: broker, interval: relayEvery, batch: 200}

	// M8：KAFKA_BROKERS 非空时启用 Kafka 旁路 relay（不参与 /readyz：Kafka 故障不应摘掉下单流量）
	var kr *kafkaRelay
	cleanup := []func(){func() { _ = invConn.Close(); _ = priceConn.Close(); _ = riskConn.Close() }, broker.Close, pool.Close}
	if brokers := platform.KafkaBrokers(platform.Env("KAFKA_BROKERS", "")); len(brokers) > 0 {
		kr, err = newKafkaRelay(pool, brokers, relayEvery, 500)
		if err != nil {
			log.Error("kafka client", "err", err)
			os.Exit(1)
		}
		cleanup = append([]func(){kr.Close}, cleanup...)
		log.Info("kafka relay enabled", "brokers", brokers, "topic", platform.OrderEventsTopic)
	}
	registerHTTP(ops.Mux, svc, pool, kr)

	app := &platform.App{
		Name:     "order",
		Ops:      ops,
		HTTPAddr: platform.Env("HTTP_ADDR", ":8080"),
		GRPCAddr: platform.Env("GRPC_ADDR", ":9090"),
		GRPC:     grpcSrv,
		Workers: []func(context.Context){
			relay.Run,
			relay.RunBacklogGauge,
			func(ctx context.Context) { runArchiveJob(ctx, pool, time.Minute, kr != nil) },
			func(ctx context.Context) { runRetentionJob(ctx, pool, time.Minute) },
			func(ctx context.Context) {
				broker.Consume(ctx, "order.payment-events", []string{"payment.succeeded", "payment.failed"}, 32, 4,
					(&paymentConsumer{db: pool}).Handle)
			},
		},
		Cleanup: append(cleanup, platform.FlushTracing(shutdownTracing)),
	}
	if kr != nil {
		app.Workers = append(app.Workers, kr.Run, kr.RunBacklogGauge)
	}
	if err := app.Run(); err != nil {
		slog.Error("exited with error", "err", err)
		os.Exit(1)
	}
}
