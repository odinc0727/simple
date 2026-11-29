package main

import (
	"context"
	"encoding/json"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	orderv1 "simple/contracts/order/v1"
	"simple/platform"

	"go.opentelemetry.io/otel/trace"
)

// HTTP/JSON 入口：便于 curl 调试与 k6 压测；逻辑与 gRPC 入口完全一致。
// Go 1.22+ ServeMux 支持方法与路径参数：https://pkg.go.dev/net/http#hdr-Patterns-ServeMux
//
//	POST /v1/orders        下单。请求体见 placeOrderBody；也可通过 Idempotency-Key 请求头传幂等键
//	GET  /v1/orders/{id}   查询订单
//	GET  /debug/outbox     outbox 积压、最近任务运行情况、relay 状态（任务状态可观测）
type placeOrderBody struct {
	CustomerID string `json:"customer_id"`
	Items      []struct {
		ProductID string `json:"product_id"`
		Quantity  int32  `json:"quantity"`
	} `json:"items"`
	ShipTo struct {
		Lon float64 `json:"lon"`
		Lat float64 `json:"lat"`
	} `json:"ship_to"`
	IdempotencyKey string `json:"idempotency_key"`
}

func registerHTTP(mux *http.ServeMux, svc *orderService, db *pgxpool.Pool, kr *kafkaRelay) {
	mux.HandleFunc("POST /v1/orders", func(w http.ResponseWriter, r *http.Request) {
		var body placeOrderBody
		r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			platform.WriteJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json: " + err.Error()})
			return
		}
		req := &orderv1.PlaceOrderRequest{
			CustomerId: body.CustomerID, ShipToLon: body.ShipTo.Lon, ShipToLat: body.ShipTo.Lat,
			IdempotencyKey: body.IdempotencyKey,
		}
		if k := r.Header.Get("Idempotency-Key"); k != "" {
			req.IdempotencyKey = k
		}
		for _, it := range body.Items {
			req.Items = append(req.Items, &orderv1.OrderItemInput{ProductId: it.ProductID, Quantity: it.Quantity})
		}
		// 整个下单请求的总超时（包含计价、预占、写库）
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		o, err := svc.PlaceOrder(ctx, req)
		writeTraceID(w, ctx)
		if err != nil {
			writeStatusErr(w, err)
			return
		}
		platform.WriteJSON(w, http.StatusCreated, o)
	})

	mux.HandleFunc("GET /v1/orders/{id}", func(w http.ResponseWriter, r *http.Request) {
		o, err := svc.GetOrder(r.Context(), r.PathValue("id"))
		writeTraceID(w, r.Context())
		if err != nil {
			writeStatusErr(w, err)
			return
		}
		platform.WriteJSON(w, http.StatusOK, o)
	})

	mux.HandleFunc("GET /debug/outbox", func(w http.ResponseWriter, r *http.Request) {
		out := map[string]any{}
		if rows, err := db.Query(r.Context(), `SELECT * FROM ops.v_outbox_status WHERE source = 'order_svc'`); err == nil {
			out["outbox"], _ = pgx.CollectRows(rows, pgx.RowToMap)
		}
		if rows, err := db.Query(r.Context(), `SELECT * FROM ops.v_job_latest`); err == nil {
			out["jobs"], _ = pgx.CollectRows(rows, pgx.RowToMap)
		}
		// Kafka 旁路（M8）：relay 状态 + 未投递到 Kafka 的积压
		kafka := kr.Status()
		if kr != nil {
			if rows, err := db.Query(r.Context(), `SELECT * FROM order_svc.v_outbox_kafka_status`); err == nil {
				kafka["backlog"], _ = pgx.CollectRows(rows, pgx.RowToMap)
			}
		}
		out["kafka"] = kafka
		platform.WriteJSON(w, http.StatusOK, out)
	})
}

// writeTraceID 把当前请求的 trace id 写到响应头，便于 k6 / curl 把失败样本对到 Tempo 与日志。
func writeTraceID(w http.ResponseWriter, ctx context.Context) {
	if sc := trace.SpanFromContext(ctx).SpanContext(); sc.IsValid() {
		w.Header().Set("Trace-Id", sc.TraceID().String())
	}
}

// writeStatusErr 把 gRPC 状态码映射为 HTTP 状态码（与 grpc-gateway 的映射规则一致）：
// https://github.com/grpc-ecosystem/grpc-gateway/blob/main/runtime/errors.go
func writeStatusErr(w http.ResponseWriter, err error) {
	st := status.Convert(err)
	code := map[codes.Code]int{
		codes.InvalidArgument:    http.StatusBadRequest,
		codes.NotFound:           http.StatusNotFound,
		codes.FailedPrecondition: http.StatusConflict,
		codes.PermissionDenied:   http.StatusForbidden,
		codes.ResourceExhausted:  http.StatusTooManyRequests,
		codes.Unavailable:        http.StatusServiceUnavailable,
		codes.DeadlineExceeded:   http.StatusGatewayTimeout,
	}[st.Code()]
	if code == 0 {
		code = http.StatusInternalServerError
	}
	if code == http.StatusServiceUnavailable || code == http.StatusTooManyRequests {
		w.Header().Set("Retry-After", "1")
	}
	platform.WriteJSON(w, code, map[string]string{"code": st.Code().String(), "error": st.Message()})
}
