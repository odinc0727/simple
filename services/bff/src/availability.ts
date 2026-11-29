/**
 * 商品可售量（inventory 服务 GetAvailability，gRPC）。
 *
 * 为什么不再查库：拆分前 BFF 直接读 ops.v_product_available（底层是 inventory_svc.stock），库存表结构因此成了 BFF 的
 * 隐式契约；现在库存数据只经 inventory 的 proto 契约暴露（contracts/proto/simple/inventory/v1/inventory.proto），
 * platform/db/migrations/0028 删除了该视图。
 *
 * 批量：同一事件循环轮次里所有 load(id) 合并成一次 RPC（每次最多 200 个 id，超过则分片并发），
 *   商品列表 20 个商品 = 1 次调用；订单详情的 N 个明细也只调用 1 次（思路同 DataLoader：https://github.com/graphql/dataloader）。
 *   可售量是全局数据（与客户无关），跨请求合并是安全的。
 * 不缓存：可售量随下单实时变化，商品目录缓存（cache.ts）只缓存目录字段，可售量每次现取。
 * 降级：inventory 不可用 / 超时 → 该批全部按 0 返回（前端显示“缺货”，下单时 order 仍以 inventory 的预占为准，不会超卖），
 *   计数 bff_degraded_total{reason="inventory_unavailable"}，不让商品浏览整体失败。
 */
export type FetchAvailability = (productIds: string[]) => Promise<Map<string, number>>;

export const MAX_IDS_PER_CALL = 200;

export class AvailabilityBatcher {
  private pending = new Map<string, ((n: number) => void)[]>();
  private scheduled = false;

  // 不用 TS 参数属性（constructor(private x)）：node --test 的类型擦除模式不支持，见 https://nodejs.org/api/typescript.html
  private readonly fetch: FetchAvailability;
  private readonly onDegraded: (err: unknown) => void;

  constructor(fetch: FetchAvailability, onDegraded: (err: unknown) => void) {
    this.fetch = fetch;
    this.onDegraded = onDegraded;
  }

  load(productId: string): Promise<number> {
    return new Promise((resolve) => {
      const waiters = this.pending.get(productId);
      if (waiters) waiters.push(resolve);
      else this.pending.set(productId, [resolve]);
      if (!this.scheduled) {
        this.scheduled = true;
        // setImmediate：等本轮所有 resolver 都登记完再发（process.nextTick 太早，Promise 链上的 resolver 还没执行）
        setImmediate(() => void this.flush());
      }
    });
  }

  /** 一组商品的可售量（顺序与入参一致） */
  loadMany(productIds: string[]): Promise<number[]> {
    return Promise.all(productIds.map((id) => this.load(id)));
  }

  private async flush(): Promise<void> {
    const batch = this.pending;
    this.pending = new Map();
    this.scheduled = false;
    const ids = [...batch.keys()];
    const chunks: string[][] = [];
    for (let i = 0; i < ids.length; i += MAX_IDS_PER_CALL) chunks.push(ids.slice(i, i + MAX_IDS_PER_CALL));
    await Promise.all(chunks.map(async (chunk) => {
      let got: Map<string, number>;
      try {
        got = await this.fetch(chunk);
      } catch (err) {
        this.onDegraded(err);
        got = new Map();
      }
      for (const id of chunk) for (const resolve of batch.get(id)!) resolve(got.get(id) ?? 0);
    }));
  }
}
