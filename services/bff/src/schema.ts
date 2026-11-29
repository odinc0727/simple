/**
 * GraphQL Schema（SDL）。规范：https://spec.graphql.org/
 *
 * 金额统一用“分”（Int，32 位足够演示数据；真实系统可改为自定义标量 / String）。
 * 客户身份：演示环境由请求头 x-customer-id 提供（APISIX 在生产应校验 JWT 后注入该头）。
 */
export const typeDefs = /* GraphQL */ `
  type Customer {
    id: ID!
    name: String!
    tier: String!
  }

  type Product {
    id: ID!
    sku: String!
    name: String!
    category: String!
    priceCents: Int!
    "各仓库可用库存之和（inventory 服务 GetAvailability；不缓存，库存服务不可用时为 0）"
    available: Int!
    "相似商品：C++ bRPC recommendation 服务（pgvector HNSW）。服务不可用时降级为空列表。"
    similar(limit: Int = 3): [SimilarProduct!]!
  }

  "两级类目树（catalog.categories）：一级类目的 children 是叶子类目"
  type Category {
    code: ID!
    name: String!
    children: [Category!]!
  }

  type SimilarProduct {
    id: ID!
    sku: String!
    name: String!
    distance: Float!
  }

  type OrderItem {
    productId: ID!
    product: Product
    quantity: Int!
    unitPriceCents: Int!
  }

  type StatusChange {
    fromStatus: String
    toStatus: String!
    changedAt: String!
    changedBy: String!
  }

  type Order {
    id: ID!
    customerId: ID!
    "created / paid / shipped / completed / cancelled"
    status: String!
    subtotalCents: Int!
    discountCents: Int!
    totalCents: Int!
    "计价链路降级（使用原价）时为 true"
    pricingDegraded: Boolean!
    createdAt: String!
    items: [OrderItem!]!
    "状态流转历史（order 服务 GetOrderTimeline，按客户归属过滤）"
    timeline: [StatusChange!]!
  }

  type OrderSummary {
    id: ID!
    status: String!
    totalCents: Int!
    itemCount: Int!
    createdAt: String!
  }

  "异步任务可见性：outbox / inbox / 定时任务"
  type OutboxStatus {
    source: String!
    status: String!
    "estimated 为 true 时是按表统计信息估算的行数（published 行，见 platform/db/migrations/0020.4）"
    messages: Int!
    "仅 pending / dead 有值；published 需要全表扫描才能得到，返回 null"
    maxAttempts: Int
    oldestAgeSeconds: Int
    estimated: Boolean!
  }
  type InboxStatus {
    consumer: String!
    eventType: String!
    "estimated 为 true 时是按表统计信息估算的累计条数；last5m / lastReceivedAt 始终精确"
    total: Int!
    last5m: Int!
    lastReceivedAt: String
    estimated: Boolean!
  }
  type JobStatus {
    jobName: String!
    status: String!
    startedAt: String
    finishedAt: String
    affected: Int
    detail: String
  }
  type TaskStatus {
    outbox: [OutboxStatus!]!
    inbox: [InboxStatus!]!
    jobs: [JobStatus!]!
  }

  type PaymentResult {
    orderId: ID!
    accepted: Boolean!
    httpStatus: Int!
  }

  input OrderItemInput {
    productId: ID!
    quantity: Int!
  }

  input PlaceOrderInput {
    items: [OrderItemInput!]!
    shipToLon: Float!
    shipToLat: Float!
    "客户端生成的幂等键（重试安全）；缺省时 BFF 生成"
    idempotencyKey: String
  }

  type Query {
    customers: [Customer!]!
    categories: [Category!]!
    "在售商品，按 sku 键集分页：after 传上一页最后一个 sku；category 可以是一级或叶子类目编码；limit 默认 20、最多 50"
    products(category: String, after: String, limit: Int = 20): [Product!]!
    "商品名子串搜索（1~50 字符，% _ 按字面匹配），分页同 products"
    searchProducts(query: String!, after: String, limit: Int = 20): [Product!]!
    product(id: ID!): Product
    "当前客户（x-customer-id）的订单"
    order(id: ID!): Order
    myOrders(limit: Int = 10): [OrderSummary!]!
    taskStatus: TaskStatus!
  }

  type Mutation {
    placeOrder(input: PlaceOrderInput!): Order!
    "仅演示环境（PAYMENT_SIMULATOR=true）：模拟支付渠道回调"
    simulatePayment(orderId: ID!, succeed: Boolean!): PaymentResult!
  }
`;
