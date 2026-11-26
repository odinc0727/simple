/**
 * 前端用到的全部 GraphQL 操作（与 services/bff 的 schema 对应），集中定义便于检索与类型对照。
 * 参考：gql 与查询 https://www.apollographql.com/docs/react/data/queries
 *       GraphQL 查询语言 https://graphql.org/learn/queries/
 */
import { gql } from '@apollo/client';

export const CUSTOMERS = gql`
  query Customers { customers { id name tier } }
`;

// 商品分页（每页 20，按 sku）；有搜索词时改用 searchProducts。真实数据 2 万 SKU，不再一次取全部
export const PRODUCTS = gql`
  query Products($category: String, $q: String!, $search: Boolean!) {
    categories { code name }
    products(category: $category, limit: 20) @skip(if: $search) {
      id sku name category priceCents available
      similar(limit: 2) { id sku name distance }
    }
    searchProducts(query: $q, limit: 20) @include(if: $search) {
      id sku name category priceCents available
      similar(limit: 2) { id sku name distance }
    }
  }
`;

export const PLACE_ORDER = gql`
  mutation PlaceOrder($input: PlaceOrderInput!) {
    placeOrder(input: $input) { id status totalCents discountCents pricingDegraded }
  }
`;

export const ORDER = gql`
  query Order($id: ID!) {
    order(id: $id) {
      id status subtotalCents discountCents totalCents pricingDegraded createdAt
      items { productId quantity unitPriceCents product { sku name } }
      timeline { fromStatus toStatus changedAt changedBy }
    }
  }
`;

export const MY_ORDERS = gql`
  query MyOrders { myOrders(limit: 10) { id status totalCents itemCount createdAt } }
`;

export const TASK_STATUS = gql`
  query TaskStatus {
    taskStatus {
      outbox { source status messages maxAttempts oldestAgeSeconds estimated }
      inbox { consumer eventType total last5m lastReceivedAt estimated }
      jobs { jobName status finishedAt affected detail }
    }
  }
`;

export const SIMULATE_PAYMENT = gql`
  mutation SimulatePayment($orderId: ID!, $succeed: Boolean!) {
    simulatePayment(orderId: $orderId, succeed: $succeed) { orderId accepted httpStatus }
  }
`;
