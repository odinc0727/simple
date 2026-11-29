// service.go —— 下单核心流程（gRPC 与 HTTP/JSON 两个入口共用 orderService）
//
// PlaceOrder：
//  1. quote：调 pricing（bRPC）算价，失败时降级为原价（order_degraded_total{reason="pricing_unavailable"}）
//  2. assessRisk：调 risk（bRPC），不可用时 fail-open 放行（order_degraded_total{reason="risk_unavailable"}）
//  3. reserve：调 inventory 按最近仓库预占
//  4. SELECT order_svc.place_order(...)：同一事务写订单与 outbox（Idempotency-Key 去重，重放时释放本次预占）
//  5. 落库失败 → compensate 释放预占（Saga 补偿）
// mapDBErr 把 PostgreSQL SQLSTATE 映射为 gRPC 状态码。
//
// 参考：
//   gRPC 状态码 https://grpc.io/docs/guides/status-codes/
//   Saga https://microservices.io/patterns/data/saga.html
//   PostgreSQL 错误码 https://www.postgresql.org/docs/current/errcodes-appendix.html
//   pgx https://pkg.go.dev/github.com/jackc/pgx/v5

package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"go.opentelemetry.io/otel/trace"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	inventoryv1 "simple/contracts/inventory/v1"
	orderv1 "simple/contracts/order/v1"
	pricingv1 "simple/contracts/pricing/v1"
	riskv1 "simple/contracts/risk/v1"
	"simple/platform"
)

var (
	ordersPlaced = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "order_place_total",
		Help: "下单结果计数（created / duplicate / insufficient_stock / quota_exceeded / risk_rejected / error）",
	}, []string{"result"})
	degradations = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "order_degraded_total",
		Help: "降级次数（pricing_unavailable：计价服务不可用改用原价；promotion：促销降级；risk_unavailable：风控不可用放行）",
	}, []string{"reason"})
	compensations = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "order_compensation_total",
		Help: "下单失败后释放库存预占的补偿次数",
	}, []string{"result"})
)

// orderService 是下单核心逻辑，gRPC 与 HTTP 两个入口共用。
type orderService struct {
	db               *pgxpool.Pool
	inventory        inventoryv1.InventoryServiceClient
	pricing          pricingv1.PricingServiceClient
	risk             riskv1.RiskServiceClient
	pricingTimeout   time.Duration
	riskTimeout      time.Duration
	inventoryTimeout time.Duration
	idem             *idemCache // Idempotency-Key 的 Redis 快速路径（nil / Redis 故障时回落数据库），见 idem_cache.go
}

type placeItem struct {
	ProductID      string `json:"product_id"`
	Quantity       int32  `json:"quantity"`
	UnitPriceCents int64  `json:"unit_price_cents"`
}

// PlaceOrder 见 main.go 顶部的流程说明。返回 gRPC status 错误，HTTP 层再映射为 HTTP 状态码。
func (s *orderService) PlaceOrder(ctx context.Context, req *orderv1.PlaceOrderRequest) (*orderv1.Order, error) {
	customerID, err := uuid.Parse(req.GetCustomerId())
	if err != nil {
		return nil, status.Error(codes.InvalidArgument, "customer_id must be a UUID")
	}
	if len(req.GetItems()) == 0 || len(req.GetItems()) > 50 {
		return nil, status.Error(codes.InvalidArgument, "items must contain 1..50 lines")
	}

	// ---- 0. 幂等快速路径：同一 (customer_id, Idempotency-Key) 已下过单 → 直接返回，不调下游、不预占库存 ----
	idemKeyStr := strings.TrimSpace(req.GetIdempotencyKey())
	if id, ok := s.idem.lookup(ctx, customerID.String(), idemKeyStr); ok {
		if o, err := s.GetOrder(ctx, id.String()); err == nil {
			ordersPlaced.WithLabelValues("duplicate").Inc()
			return o, nil
		}
		// 缓存指向的订单查不到（极少见）：忽略缓存，走完整流程，由数据库唯一约束裁决
	}

	// ---- 1. 读商品原价 ----
	ids := make([]string, 0, len(req.GetItems()))
	for _, it := range req.GetItems() {
		if _, err := uuid.Parse(it.GetProductId()); err != nil || it.GetQuantity() <= 0 || it.GetQuantity() > 1000 {
			return nil, status.Errorf(codes.InvalidArgument, "invalid item %q", it.GetProductId())
		}
		ids = append(ids, it.GetProductId())
	}
	prices := map[string]int64{}
	rows, err := s.db.Query(ctx, `SELECT id::text, price_cents FROM catalog.products WHERE id = ANY($1::uuid[]) AND active`, ids)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "load prices: %v", err)
	}
	for rows.Next() {
		var id string
		var p int64
		if err := rows.Scan(&id, &p); err != nil {
			rows.Close()
			return nil, status.Errorf(codes.Internal, "scan price: %v", err)
		}
		prices[id] = p
	}
	rows.Close()
	// 必须检查 rows.Err()：连接在读取结果途中断开（例如主库切换时 HAProxy 切断会话）时 rows.Next() 只是返回 false，
	// 不检查就会把“没读到行”误判为商品不存在而返回 404。2026-11-26 Patroni 切换演练中实测出现过 1 次。
	//   https://pkg.go.dev/github.com/jackc/pgx/v5#Rows
	if err := rows.Err(); err != nil {
		return nil, status.Errorf(codes.Unavailable, "load prices: %v", err)
	}
	items := make([]placeItem, 0, len(req.GetItems()))
	for _, it := range req.GetItems() {
		p, ok := prices[it.GetProductId()]
		if !ok {
			return nil, status.Errorf(codes.NotFound, "product %s not found or inactive", it.GetProductId())
		}
		items = append(items, placeItem{it.GetProductId(), it.GetQuantity(), p})
	}

	// ---- 2. 计价（C++ bRPC），失败降级为原价 ----
	subtotal, discount, degraded := s.quote(ctx, customerID.String(), items)

	// ---- 2b. 风控 ----
	if err := s.assessRisk(ctx, customerID.String(), subtotal-discount, req); err != nil {
		return nil, err
	}

	// ---- 3. 预占库存 ----
	orderID, err := uuid.NewV7() // RFC 9562 UUIDv7，与数据库 uuidv7() 同一格式
	if err != nil {
		return nil, status.Errorf(codes.Internal, "uuidv7: %v", err)
	}
	if err := s.reserve(ctx, orderID.String(), req); err != nil {
		return nil, err
	}

	// ---- 4. 原子写 订单 + 明细 + outbox ----
	itemsJSON, _ := json.Marshal(items)
	// 把当前 span 的 traceparent 随 outbox 行落库，relay 发布时继续这条链路
	headersJSON, _ := json.Marshal(platform.InjectMap(ctx, map[string]string{"source": "order"}))
	var idemKey *string
	if idemKeyStr != "" {
		idemKey = &idemKeyStr
	}
	var savedID uuid.UUID
	err = s.db.QueryRow(ctx,
		`SELECT order_svc.place_order($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`,
		orderID, customerID, itemsJSON, subtotal, discount, degraded,
		req.GetShipToLon(), req.GetShipToLat(), idemKey, headersJSON).Scan(&savedID)
	if err != nil {
		// ---- 5. 补偿：释放刚才的预占 ----
		s.compensate(orderID.String(), "place_order failed")
		return nil, s.mapDBErr(ctx, err)
	}
	if savedID != orderID {
		// 幂等命中：之前已用同一 idempotency_key 下过单，本次预占需要释放
		s.compensate(orderID.String(), "idempotent replay")
		ordersPlaced.WithLabelValues("duplicate").Inc()
		s.idem.store(ctx, customerID.String(), idemKeyStr, savedID)
		return s.GetOrder(ctx, savedID.String())
	}
	ordersPlaced.WithLabelValues("created").Inc()
	s.idem.store(ctx, customerID.String(), idemKeyStr, savedID)
	return s.GetOrder(ctx, savedID.String())
}

func (s *orderService) quote(ctx context.Context, customerID string, items []placeItem) (subtotal, discount int64, degraded bool) {
	for _, it := range items {
		subtotal += it.UnitPriceCents * int64(it.Quantity)
	}
	qctx, cancel := context.WithTimeout(ctx, s.pricingTimeout)
	defer cancel()
	qreq := &pricingv1.QuoteRequest{CustomerId: customerID}
	for _, it := range items {
		qreq.Items = append(qreq.Items, &pricingv1.QuoteItem{ProductId: it.ProductID, Quantity: it.Quantity, UnitPriceCents: it.UnitPriceCents})
	}
	resp, err := s.pricing.Quote(qctx, qreq)
	if err != nil {
		degradations.WithLabelValues("pricing_unavailable").Inc()
		slog.WarnContext(ctx, "pricing unavailable, degrade to list price", "err", err)
		return subtotal, 0, true
	}
	if resp.GetPromotionDegraded() {
		degradations.WithLabelValues("promotion").Inc()
	}
	return resp.GetSubtotalCents(), resp.GetDiscountCents(), resp.GetPromotionDegraded()
}

// assessRisk 调用 C++ risk 服务。fail-open：风控超时/不可用时放行，避免成为下单链路单点。
func (s *orderService) assessRisk(ctx context.Context, customerID string, total int64, req *orderv1.PlaceOrderRequest) error {
	var qty int32
	for _, it := range req.GetItems() {
		qty += it.GetQuantity()
	}
	rctx, cancel := context.WithTimeout(ctx, s.riskTimeout)
	defer cancel()
	resp, err := s.risk.Assess(rctx, &riskv1.AssessRequest{
		CustomerId: customerID, TotalCents: total, TotalQuantity: qty,
		ShipToLon: req.GetShipToLon(), ShipToLat: req.GetShipToLat(),
	})
	if err != nil {
		degradations.WithLabelValues("risk_unavailable").Inc()
		slog.WarnContext(ctx, "risk unavailable, fail-open", "err", err)
		return nil
	}
	if resp.GetDecision() == riskv1.Decision_DECISION_REJECT {
		ordersPlaced.WithLabelValues("risk_rejected").Inc()
		return status.Errorf(codes.PermissionDenied, "rejected by risk control: %v", resp.GetReasons())
	}
	return nil
}

func (s *orderService) reserve(ctx context.Context, orderID string, req *orderv1.PlaceOrderRequest) error {
	rctx, cancel := context.WithTimeout(ctx, s.inventoryTimeout)
	defer cancel()
	rreq := &inventoryv1.ReserveRequest{OrderId: orderID, ShipToLon: req.GetShipToLon(), ShipToLat: req.GetShipToLat()}
	for _, it := range req.GetItems() {
		rreq.Items = append(rreq.Items, &inventoryv1.ReserveItem{ProductId: it.GetProductId(), Quantity: it.GetQuantity()})
	}
	_, err := s.inventory.Reserve(rctx, rreq)
	switch status.Code(err) {
	case codes.OK:
		return nil
	case codes.FailedPrecondition:
		ordersPlaced.WithLabelValues("insufficient_stock").Inc()
		return status.Error(codes.FailedPrecondition, "insufficient stock")
	case codes.InvalidArgument:
		return err
	default:
		// 降级提示：库存服务超时 / 不可用时快速失败，提示用户稍后重试
		ordersPlaced.WithLabelValues("error").Inc()
		code := status.Code(err)
		slog.ErrorContext(ctx, "inventory reserve failed", "order_id", orderID, "grpc_code", code.String(), "err", err)
		if code == codes.DeadlineExceeded {
			// 超时情况下预占可能已经成功：尝试释放，TTL 兜底
			s.compensate(orderID, "reserve timeout")
		}
		return status.Errorf(codes.Unavailable, "inventory busy, please retry later (%v)", code)
	}
}

// compensate 在后台释放预占（使用独立 context，不受请求取消影响）。
func (s *orderService) compensate(orderID, reason string) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_, err := s.inventory.Release(ctx, &inventoryv1.ReleaseRequest{OrderId: orderID, Reason: reason})
		result := "ok"
		if err != nil {
			result = "failed" // 失败也没关系：预占 TTL 到期后 inventory 会自动释放
			slog.Warn("compensation failed, reservation will expire by TTL", "order_id", orderID, "err", err)
		}
		compensations.WithLabelValues(result).Inc()
	}()
}

// mapDBErr 把数据库错误映射为 gRPC 状态。未识别的错误只记日志，对外返回不含 SQL 细节的通用信息
// （演练中发现原实现把约束名 / SQL 报错原文透传给了客户端），客户端凭 trace_id 找运维排查。
func (s *orderService) mapDBErr(ctx context.Context, err error) error {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch {
		case strings.HasPrefix(pgErr.Message, "order_quota_exceeded"):
			ordersPlaced.WithLabelValues("quota_exceeded").Inc()
			return status.Error(codes.ResourceExhausted, pgErr.Message)
		case pgErr.Code == "23503":
			return status.Error(codes.InvalidArgument, pgErr.Message)
		}
	}
	ordersPlaced.WithLabelValues("error").Inc()
	slog.ErrorContext(ctx, "place order failed", "err", err)
	return status.Errorf(codes.Internal, "internal error (trace_id=%s)", trace.SpanContextFromContext(ctx).TraceID())
}

// GetOrder 读取订单与明细。
func (s *orderService) GetOrder(ctx context.Context, id string) (*orderv1.Order, error) {
	if _, err := uuid.Parse(id); err != nil {
		return nil, status.Error(codes.InvalidArgument, "order_id must be a UUID")
	}
	o := &orderv1.Order{}
	var created time.Time
	err := s.db.QueryRow(ctx,
		`SELECT id::text, customer_id::text, status, subtotal_cents, discount_cents, total_cents, pricing_degraded, created_at
		   FROM order_svc.orders WHERE id = $1`, id).
		Scan(&o.OrderId, &o.CustomerId, &o.Status, &o.SubtotalCents, &o.DiscountCents, &o.TotalCents, &o.PricingDegraded, &created)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, status.Error(codes.NotFound, "order not found")
	}
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "get order: %v", err)
	}
	o.CreatedAt = created.UTC().Format(time.RFC3339Nano)
	rows, err := s.db.Query(ctx, `SELECT product_id::text, quantity, unit_price_cents FROM order_svc.order_items WHERE order_id = $1`, id)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "get items: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		it := &orderv1.OrderItem{}
		if err := rows.Scan(&it.ProductId, &it.Quantity, &it.UnitPriceCents); err != nil {
			return nil, status.Errorf(codes.Internal, "scan item: %v", err)
		}
		o.Items = append(o.Items, it)
	}
	return o, rows.Err()
}

// grpcHandler 是 gRPC 入口适配层。
type grpcHandler struct {
	orderv1.UnimplementedOrderServiceServer
	svc *orderService
}

func (h *grpcHandler) PlaceOrder(ctx context.Context, req *orderv1.PlaceOrderRequest) (*orderv1.PlaceOrderResponse, error) {
	o, err := h.svc.PlaceOrder(ctx, req)
	if err != nil {
		return nil, err
	}
	return &orderv1.PlaceOrderResponse{Order: o}, nil
}

func (h *grpcHandler) GetOrder(ctx context.Context, req *orderv1.GetOrderRequest) (*orderv1.GetOrderResponse, error) {
	o, err := h.svc.GetOrder(ctx, req.GetOrderId())
	if err != nil {
		return nil, err
	}
	return &orderv1.GetOrderResponse{Order: o}, nil
}

// ---- 客户读路径（ListCustomerOrders / GetOrderTimeline） ----
// 以前 BFF 直接查 order_svc.orders（RLS 策略 orders_bff_own + SET app.customer_id）与 order_svc.order_timeline()，
// 订单表结构因此成了 BFF 的隐式契约；现在只通过本服务的 gRPC 契约暴露（services/order/migrations/0028 收回授权）。
// 查询写法沿用原 SQL 的性能结论（docs/db-performance.md）：
//   - 最近 N 单：(customer_id, created_at DESC) 索引给出顺序，LATERAL 只聚合这 N 单的明细件数
//   - 时间线：changed_at >= created_at - 1 day 让分区表在执行期裁剪（0019）

// clampLimit 把 limit 限制在 [1, 50]，<=0 时取 20（与 BFF 原来的分页约定一致）。
func clampLimit(n int32) int32 {
	switch {
	case n <= 0:
		return 20
	case n > 50:
		return 50
	}
	return n
}

func (s *orderService) ListCustomerOrders(ctx context.Context, customerID string, limit int32) ([]*orderv1.OrderSummary, error) {
	if _, err := uuid.Parse(customerID); err != nil {
		return nil, status.Error(codes.InvalidArgument, "customer_id must be a UUID")
	}
	rows, err := s.db.Query(ctx,
		`SELECT o.id::text, o.status, o.total_cents, coalesce(i.item_count, 0)::int, o.created_at
		   FROM order_svc.orders o
		   LEFT JOIN LATERAL (SELECT sum(quantity) AS item_count
		                        FROM order_svc.order_items WHERE order_id = o.id) i ON true
		  WHERE o.customer_id = $1
		  ORDER BY o.created_at DESC
		  LIMIT $2`, customerID, clampLimit(limit))
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "list orders: %v", err)
	}
	defer rows.Close()
	var out []*orderv1.OrderSummary
	for rows.Next() {
		o := &orderv1.OrderSummary{}
		var created time.Time
		if err := rows.Scan(&o.OrderId, &o.Status, &o.TotalCents, &o.ItemCount, &created); err != nil {
			return nil, status.Errorf(codes.Internal, "scan order: %v", err)
		}
		o.CreatedAt = created.UTC().Format(time.RFC3339Nano)
		out = append(out, o)
	}
	if err := rows.Err(); err != nil {
		return nil, status.Errorf(codes.Unavailable, "list orders: %v", err)
	}
	return out, nil
}

func (s *orderService) GetOrderTimeline(ctx context.Context, orderID, customerID string) ([]*orderv1.StatusChange, error) {
	if _, err := uuid.Parse(orderID); err != nil {
		return nil, status.Error(codes.InvalidArgument, "order_id must be a UUID")
	}
	if _, err := uuid.Parse(customerID); err != nil {
		return nil, status.Error(codes.InvalidArgument, "customer_id must be a UUID")
	}
	// 订单不属于该客户时子查询为 NULL，changed_at >= NULL 不成立 → 空列表
	rows, err := s.db.Query(ctx,
		`SELECT coalesce(h.from_status, ''), h.to_status, h.changed_at, h.changed_by
		   FROM order_svc.order_status_history h
		  WHERE h.order_id = $1
		    AND h.changed_at >= (SELECT o.created_at - interval '1 day'
		                           FROM order_svc.orders o
		                          WHERE o.id = $1 AND o.customer_id = $2)
		  ORDER BY h.changed_at, h.id`, orderID, customerID)
	if err != nil {
		return nil, status.Errorf(codes.Unavailable, "get timeline: %v", err)
	}
	defer rows.Close()
	var out []*orderv1.StatusChange
	for rows.Next() {
		c := &orderv1.StatusChange{}
		var at time.Time
		if err := rows.Scan(&c.FromStatus, &c.ToStatus, &at, &c.ChangedBy); err != nil {
			return nil, status.Errorf(codes.Internal, "scan timeline: %v", err)
		}
		c.ChangedAt = at.UTC().Format(time.RFC3339Nano)
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return nil, status.Errorf(codes.Unavailable, "get timeline: %v", err)
	}
	return out, nil
}

func (h *grpcHandler) ListCustomerOrders(ctx context.Context, req *orderv1.ListCustomerOrdersRequest) (*orderv1.ListCustomerOrdersResponse, error) {
	orders, err := h.svc.ListCustomerOrders(ctx, req.GetCustomerId(), req.GetLimit())
	if err != nil {
		return nil, err
	}
	return &orderv1.ListCustomerOrdersResponse{Orders: orders}, nil
}

func (h *grpcHandler) GetOrderTimeline(ctx context.Context, req *orderv1.GetOrderTimelineRequest) (*orderv1.GetOrderTimelineResponse, error) {
	changes, err := h.svc.GetOrderTimeline(ctx, req.GetOrderId(), req.GetCustomerId())
	if err != nil {
		return nil, err
	}
	return &orderv1.GetOrderTimelineResponse{Changes: changes}, nil
}
