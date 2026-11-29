package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	inventoryv1 "simple/contracts/inventory/v1"
)

var reserveResults = promauto.NewCounterVec(prometheus.CounterOpts{
	Name: "inventory_reserve_total",
	Help: "库存预占结果计数（ok / insufficient / error）",
}, []string{"result"})

// inventoryServer 实现 simple.inventory.v1.InventoryService。
// 业务逻辑全部下沉到数据库函数中（单次往返、天然事务），Go 层只负责参数校验与错误码映射。
type inventoryServer struct {
	inventoryv1.UnimplementedInventoryServiceServer
	db *pgxpool.Pool
}

const defaultTTL = 15 * time.Minute

func (s *inventoryServer) Reserve(ctx context.Context, req *inventoryv1.ReserveRequest) (*inventoryv1.ReserveResponse, error) {
	if _, err := uuid.Parse(req.GetOrderId()); err != nil {
		return nil, status.Error(codes.InvalidArgument, "order_id must be a UUID")
	}
	if len(req.GetItems()) == 0 {
		return nil, status.Error(codes.InvalidArgument, "items must not be empty")
	}
	type item struct {
		ProductID string `json:"product_id"`
		Quantity  int32  `json:"quantity"`
	}
	items := make([]item, 0, len(req.GetItems()))
	for _, it := range req.GetItems() {
		if _, err := uuid.Parse(it.GetProductId()); err != nil || it.GetQuantity() <= 0 {
			return nil, status.Errorf(codes.InvalidArgument, "invalid item %q", it.GetProductId())
		}
		items = append(items, item{it.GetProductId(), it.GetQuantity()})
	}
	itemsJSON, _ := json.Marshal(items)
	ttl := defaultTTL
	if req.GetTtlSeconds() > 0 {
		ttl = time.Duration(req.GetTtlSeconds()) * time.Second
	}

	rows, err := s.db.Query(ctx,
		`SELECT reservation_id, product_id, warehouse_code, quantity, coalesce(distance_m, 0)
		   FROM inventory_svc.reserve_stock($1, $2, $3, $4, $5)`,
		req.GetOrderId(), itemsJSON, req.GetShipToLon(), req.GetShipToLat(), ttl)
	if err != nil {
		return nil, s.mapErr(err)
	}
	defer rows.Close()
	resp := &inventoryv1.ReserveResponse{}
	for rows.Next() {
		var rid, pid uuid.UUID
		var code string
		var qty int32
		var dist float64
		if err := rows.Scan(&rid, &pid, &code, &qty, &dist); err != nil {
			return nil, s.mapErr(err)
		}
		resp.Reservations = append(resp.Reservations, &inventoryv1.Reservation{
			ReservationId: rid.String(), ProductId: pid.String(), WarehouseCode: code,
			Quantity: qty, DistanceKm: dist / 1000,
		})
	}
	if err := rows.Err(); err != nil {
		return nil, s.mapErr(err)
	}
	reserveResults.WithLabelValues("ok").Inc()
	return resp, nil
}

func (s *inventoryServer) Release(ctx context.Context, req *inventoryv1.ReleaseRequest) (*inventoryv1.ReleaseResponse, error) {
	if _, err := uuid.Parse(req.GetOrderId()); err != nil {
		return nil, status.Error(codes.InvalidArgument, "order_id must be a UUID")
	}
	var n int32
	if err := s.db.QueryRow(ctx, `SELECT inventory_svc.release_reservation($1)`, req.GetOrderId()).Scan(&n); err != nil {
		return nil, s.mapErr(err)
	}
	return &inventoryv1.ReleaseResponse{Released: n}, nil
}

func (s *inventoryServer) GetStock(ctx context.Context, req *inventoryv1.GetStockRequest) (*inventoryv1.GetStockResponse, error) {
	rows, err := s.db.Query(ctx,
		`SELECT w.code, s.on_hand, s.reserved, s.on_hand - s.reserved
		   FROM inventory_svc.stock s JOIN inventory_svc.warehouses w ON w.id = s.warehouse_id
		  WHERE s.product_id = $1 ORDER BY w.code`, req.GetProductId())
	if err != nil {
		return nil, s.mapErr(err)
	}
	defer rows.Close()
	resp := &inventoryv1.GetStockResponse{}
	for rows.Next() {
		ws := &inventoryv1.WarehouseStock{}
		if err := rows.Scan(&ws.WarehouseCode, &ws.OnHand, &ws.Reserved, &ws.Available); err != nil {
			return nil, s.mapErr(err)
		}
		resp.Stocks = append(resp.Stocks, ws)
	}
	return resp, rows.Err()
}

// maxAvailabilityIDs：GetAvailability 单次最多查询的商品数（BFF 一页最多 50 个，留余量）
const maxAvailabilityIDs = 200

// GetAvailability 批量返回各商品在所有仓库的可售量（on_hand - reserved 之和）。
// 取代 BFF 直接读 ops.v_product_available / inventory_svc.stock（platform 0028 已删除该视图）：
// 库存表结构只在本服务内部可见，对外只承诺 proto 契约（contracts/proto/simple/inventory/v1/inventory.proto）。
// SQL：unnest 请求的 id，LEFT JOIN stock 走 (product_id, warehouse_id) 唯一索引，没有库存记录的商品得 0。
func (s *inventoryServer) GetAvailability(ctx context.Context, req *inventoryv1.GetAvailabilityRequest) (*inventoryv1.GetAvailabilityResponse, error) {
	ids, err := dedupeUUIDs(req.GetProductIds(), maxAvailabilityIDs)
	if err != nil {
		return nil, err
	}
	resp := &inventoryv1.GetAvailabilityResponse{}
	if len(ids) == 0 {
		return resp, nil
	}
	rows, err := s.db.Query(ctx,
		`SELECT p.id::text, coalesce(sum(s.on_hand - s.reserved), 0)::bigint
		   FROM unnest($1::uuid[]) AS p(id)
		   LEFT JOIN inventory_svc.stock s ON s.product_id = p.id
		  GROUP BY p.id`, ids)
	if err != nil {
		return nil, s.mapErr(err)
	}
	defer rows.Close()
	got := make(map[string]int64, len(ids))
	for rows.Next() {
		var id string
		var n int64
		if err := rows.Scan(&id, &n); err != nil {
			return nil, s.mapErr(err)
		}
		got[id] = n
	}
	if err := rows.Err(); err != nil {
		return nil, s.mapErr(err)
	}
	for _, id := range ids { // 保持请求顺序
		resp.Items = append(resp.Items, &inventoryv1.ProductAvailability{ProductId: id, Available: got[id]})
	}
	return resp, nil
}

// dedupeUUIDs 校验并去重（保持首次出现的顺序，统一成小写规范形式），超过 max 个返回 INVALID_ARGUMENT。
func dedupeUUIDs(in []string, max int) ([]string, error) {
	seen := make(map[string]bool, len(in))
	out := make([]string, 0, len(in))
	for _, raw := range in {
		u, err := uuid.Parse(raw)
		if err != nil {
			return nil, status.Errorf(codes.InvalidArgument, "product_id %q must be a UUID", raw)
		}
		id := u.String()
		if !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	if len(out) > max {
		return nil, status.Errorf(codes.InvalidArgument, "at most %d product_ids per call, got %d", max, len(out))
	}
	return out, nil
}

// mapErr 把数据库错误映射为 gRPC 状态码（https://grpc.io/docs/guides/status-codes/）。
func (s *inventoryServer) mapErr(err error) error {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch {
		case strings.HasPrefix(pgErr.Message, "insufficient_stock"):
			reserveResults.WithLabelValues("insufficient").Inc()
			return status.Error(codes.FailedPrecondition, pgErr.Message)
		case pgErr.Code == "22023" || pgErr.Code == "22P02" || pgErr.Code == "23503":
			return status.Error(codes.InvalidArgument, pgErr.Message)
		case pgErr.Code == "57014" || pgErr.Code == "55P03": // statement / lock timeout 或客户端取消
			reserveResults.WithLabelValues("error").Inc()
			slog.Warn("inventory query canceled or timed out", "sqlstate", pgErr.Code, "err", err)
			return status.Error(codes.Unavailable, "inventory busy, retry later")
		}
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		reserveResults.WithLabelValues("error").Inc()
		slog.Warn("inventory context canceled or deadline exceeded", "err", err)
		return status.Error(codes.DeadlineExceeded, err.Error())
	}
	reserveResults.WithLabelValues("error").Inc()
	slog.Error("inventory query failed", "err", err)
	return status.Error(codes.Internal, fmt.Sprintf("inventory: %v", err))
}
