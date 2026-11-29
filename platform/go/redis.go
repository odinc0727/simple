package platform

import (
	"strings"
	"sync/atomic"
	"time"

	"github.com/redis/go-redis/v9"
)

// Redis 约定：Redis 只做“加速 / 防护”，永远不是事实来源 —— 任何 Redis 错误都必须让调用方走降级路径（直接查数据库），
// 业务请求不能因为 Redis 不可用而失败。部署形态是 Redis Cluster（3 主 3 从，见 docs/middleware.md#redis）。
//
// 客户端：go-redis v9 的 ClusterClient
//
//	https://redis.uptrace.dev/guide/go-redis-cluster.html
//	https://pkg.go.dev/github.com/redis/go-redis/v9#ClusterOptions
//
// 故障切换：主节点宕机后其副本在 cluster-node-timeout 后被提升；ClusterClient 遇到 MOVED / 连接错误时
// 自动刷新槽位表（ClusterSlots）并把命令发往新主，应用无需重启。
//
// 超时刻意很短（读写 200ms、建连 300ms、只重试 1 次）：缓存慢于数据库就失去意义；配合 RedisBreaker，
// Redis 整体不可用时请求只多付出一次超时，之后的冷却期内直接跳过 Redis。

// NewRedisCluster 根据逗号分隔的种子地址创建集群客户端；addrs 为空返回 nil（未启用 Redis）。
// 只需列出部分节点，客户端会通过 CLUSTER SLOTS 发现其余节点。
func NewRedisCluster(addrs, password, clientName string) *redis.ClusterClient {
	var seeds []string
	for _, a := range strings.Split(addrs, ",") {
		if a = strings.TrimSpace(a); a != "" {
			seeds = append(seeds, a)
		}
	}
	if len(seeds) == 0 {
		return nil
	}
	return redis.NewClusterClient(&redis.ClusterOptions{
		Addrs:        seeds,
		Password:     password,
		ClientName:   clientName,
		DialTimeout:  300 * time.Millisecond,
		ReadTimeout:  200 * time.Millisecond,
		WriteTimeout: 200 * time.Millisecond,
		MaxRetries:   1,
		MaxRedirects: 3, // MOVED / ASK 跟随次数（故障切换窗口内槽位迁移）
		PoolSize:     20,
		// 只读命令可发往副本：缓存命中路径在主节点宕机、副本尚未提升的窗口内仍可用
		ReadOnly:       true,
		RouteByLatency: false,
		RouteRandomly:  true,
	})
}

// RedisBreaker 是极简熔断器：一次 Redis 错误后冷却 cooldown，期间 Allow() 返回 false，调用方直接走数据库。
// 避免 Redis 整体宕机时每个请求都付出一次建连超时。并发安全。
type RedisBreaker struct {
	cooldown  time.Duration
	openUntil atomic.Int64 // UnixNano；0 表示闭合
	now       func() time.Time
}

func NewRedisBreaker(cooldown time.Duration) *RedisBreaker {
	return &RedisBreaker{cooldown: cooldown, now: time.Now}
}

// Allow 返回本次是否应访问 Redis。
func (b *RedisBreaker) Allow() bool { return b.now().UnixNano() >= b.openUntil.Load() }

// Fail 记录一次 Redis 错误，打开熔断 cooldown。
func (b *RedisBreaker) Fail() { b.openUntil.Store(b.now().Add(b.cooldown).UnixNano()) }
