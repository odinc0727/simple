/**
 * 商品目录读缓存（Redis Cluster，read-through）。
 *
 * 用途：products / product(id) 查询每次都要 JOIN 库存视图并 GROUP BY；前端首页、商品页高频访问。
 * 结果缓存 CACHE_TTL_SECONDS（默认 5 秒）：库存数量最多滞后这么久，下单时 order 服务仍以数据库为准做预占，
 * 所以短暂的展示滞后不影响正确性。
 *
 * 降级：Redis 只是加速，任何错误（未连接、超时、集群切换中）都直接查数据库，GraphQL 请求不失败：
 *   - enableOfflineQueue=false：未连上时命令立即失败，而不是排队等待
 *   - commandTimeout=200ms：慢于这个值就放弃缓存
 *   - 出错后冷却 2 秒（简单熔断）：这段时间完全跳过 Redis，避免每个请求都等一次超时
 * 主节点切换：ioredis Cluster 在 MOVED / 连接错误时刷新槽位表并重连新主（clusterRetryStrategy），无需重启 BFF。
 *
 * 文档：
 *   ioredis Cluster  https://github.com/redis/ioredis#cluster
 *   集群选项         https://redis.github.io/ioredis/interfaces/ClusterOptions.html
 *   Cache-aside 模式 https://redis.io/docs/latest/develop/clients/client-side-caching/
 *
 * 本模块刻意不导入 config.ts / log.ts（测试在原生类型擦除下直接加载本文件），依赖由调用方注入。
 */
import { Cluster } from 'ioredis';
import { Counter } from '@prometheus-io/client';

/** ReadThroughCache 用到的最小客户端接口（ioredis Cluster 满足；测试用内存实现） */
export interface KV {
  get(key: string): Promise<string | null>;
  set(key: string, value: string, mode: 'EX', seconds: number): Promise<unknown>;
}

export const cacheOps = new Counter({
  name: 'bff_cache_total',
  help: 'BFF Redis 读缓存结果（hit / miss / error / bypass）；error 与 bypass 时直接查数据库',
  labelNames: ['result'] as const,
});

export class ReadThroughCache {
  private openUntil = 0;
  // 不用 TypeScript 参数属性（constructor(private …)）：Node 原生类型擦除不支持该语法，测试直接加载本文件
  private readonly kv: KV | null;
  private readonly ttlSeconds: number;
  private readonly cooldownMs: number;
  private readonly onError: (op: string, err: unknown) => void;
  private readonly now: () => number;

  constructor(
    kv: KV | null,
    ttlSeconds: number,
    cooldownMs = 2000,
    onError: (op: string, err: unknown) => void = () => {},
    now: () => number = Date.now,
  ) {
    this.kv = kv;
    this.ttlSeconds = ttlSeconds;
    this.cooldownMs = cooldownMs;
    this.onError = onError;
    this.now = now;
  }

  /** 先读缓存，未命中 / 出错时调用 loader（数据库）并尽力回填。loader 的错误照常抛出。 */
  async get<T>(key: string, loader: () => Promise<T>): Promise<T> {
    if (!this.kv || this.ttlSeconds <= 0) return loader();
    if (this.now() < this.openUntil) {
      cacheOps.inc({ result: 'bypass' });
      return loader();
    }
    try {
      const v = await this.kv.get(key);
      if (v !== null) {
        cacheOps.inc({ result: 'hit' });
        return JSON.parse(v) as T;
      }
      cacheOps.inc({ result: 'miss' });
    } catch (err) {
      this.fail('get', err);
      return loader();
    }
    const value = await loader();
    // 回填不阻塞响应；失败只打开熔断
    this.kv.set(key, JSON.stringify(value), 'EX', this.ttlSeconds).catch((err) => this.fail('set', err));
    return value;
  }

  private fail(op: string, err: unknown): void {
    this.openUntil = this.now() + this.cooldownMs;
    cacheOps.inc({ result: 'error' });
    this.onError(op, err);
  }
}

/**
 * 由逗号分隔的种子地址创建 ioredis Cluster；地址为空返回 null（不启用缓存）。
 * 只需部分节点，客户端经 CLUSTER SLOTS 发现全部节点（节点公布的是主机名，见 compose 中的 cluster-announce-hostname）。
 */
export function createRedisCluster(addrs: string, password: string, onError: (err: unknown) => void): Cluster | null {
  const nodes = addrs.split(',').map((s) => s.trim()).filter(Boolean).map((hp) => {
    const [host, port] = hp.split(':');
    return { host: host ?? hp, port: Number(port ?? 6379) };
  });
  if (nodes.length === 0) return null;
  const cluster = new Cluster(nodes, {
    enableOfflineQueue: false,
    scaleReads: 'all', // 读可走副本：主节点宕机、副本尚未提升的窗口内缓存仍可读
    slotsRefreshTimeout: 1000,
    // 集群整体不可达时的重连间隔：200ms 递增，上限 2s，永不放弃
    clusterRetryStrategy: (times) => Math.min(times * 200, 2000),
    redisOptions: {
      password: password || undefined,
      connectionName: 'bff',
      connectTimeout: 300,
      commandTimeout: 200,
      maxRetriesPerRequest: 0,
    },
  });
  cluster.on('error', onError); // 必须监听，否则 EventEmitter 的 error 事件会让进程崩溃
  return cluster;
}
