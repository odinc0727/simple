// idem_cache.go —— Idempotency-Key 的 Redis 快速路径
//
// 没有缓存时，带同一 Idempotency-Key 的重放请求要完整走一遍：读价格 → 计价 → 风控 → 预占库存 → place_order 发现重复
// → 再补偿释放预占（service.go 的 "idempotent replay"）。客户端超时重试 / 网关重放很常见，这会白白占用 inventory。
// 有缓存时：命中 (customer_id, key) → 直接按订单 id 查库返回，不调用任何下游、不预占库存。
//
// 正确性：数据库 UNIQUE (customer_id, idempotency_key) + place_order 仍是唯一的事实来源（迁移 0005）。
//   - 缓存未命中 / Redis 不可用 / 超时 → 走原流程，结果完全相同（只是多一次预占 + 补偿）
//   - 缓存只在订单已提交后写入（SET … EX 24h），所以命中的订单 id 一定存在；万一查不到（例如数据被清理）也回落到原流程
//   - 键带 {customer_id} 哈希标签：同一客户的键落在同一槽位 https://redis.io/docs/latest/operate/oss_and_stack/reference/cluster-spec/#hash-tags
//
// 指标 order_idempotency_cache_total{result}：hit / miss / error / bypass（熔断冷却中跳过）/ stored
package main

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/redis/go-redis/v9"

	"simple/internal/platform"
)

var idemCacheOps = promauto.NewCounterVec(prometheus.CounterOpts{
	Name: "order_idempotency_cache_total",
	Help: "Idempotency-Key Redis 快速路径结果（hit / miss / error / bypass / stored）；error 与 bypass 时回落到数据库",
}, []string{"result"})

// kv 是 idemCache 用到的最小 Redis 接口（*redis.ClusterClient 满足；单元测试用内存实现）。
type kv interface {
	Get(ctx context.Context, key string) *redis.StringCmd
	Set(ctx context.Context, key string, value any, expiration time.Duration) *redis.StatusCmd
}

type idemCache struct {
	rdb     kv // nil = 未启用
	ttl     time.Duration
	breaker *platform.RedisBreaker
}

func idemKey(customerID, key string) string { return "order:idem:{" + customerID + "}:" + key }

// lookup 返回已存在的订单 id。任何错误都视为未命中（ok=false），并打开熔断。
func (c *idemCache) lookup(ctx context.Context, customerID, key string) (uuid.UUID, bool) {
	if c == nil || c.rdb == nil || key == "" {
		return uuid.Nil, false
	}
	if !c.breaker.Allow() {
		idemCacheOps.WithLabelValues("bypass").Inc()
		return uuid.Nil, false
	}
	v, err := c.rdb.Get(ctx, idemKey(customerID, key)).Result()
	switch {
	case errors.Is(err, redis.Nil):
		idemCacheOps.WithLabelValues("miss").Inc()
		return uuid.Nil, false
	case err != nil:
		c.breaker.Fail()
		idemCacheOps.WithLabelValues("error").Inc()
		slog.WarnContext(ctx, "redis idempotency lookup failed, falling back to database", "err", err)
		return uuid.Nil, false
	}
	id, err := uuid.Parse(v)
	if err != nil {
		idemCacheOps.WithLabelValues("miss").Inc()
		return uuid.Nil, false
	}
	idemCacheOps.WithLabelValues("hit").Inc()
	return id, true
}

// store 在订单提交后记录 key → 订单 id；失败只记日志。
func (c *idemCache) store(ctx context.Context, customerID, key string, orderID uuid.UUID) {
	if c == nil || c.rdb == nil || key == "" || !c.breaker.Allow() {
		return
	}
	if err := c.rdb.Set(ctx, idemKey(customerID, key), orderID.String(), c.ttl).Err(); err != nil {
		c.breaker.Fail()
		idemCacheOps.WithLabelValues("error").Inc()
		slog.WarnContext(ctx, "redis idempotency store failed (ignored)", "err", err)
		return
	}
	idemCacheOps.WithLabelValues("stored").Inc()
}
