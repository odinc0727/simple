import { gql } from '@apollo/client';

export const CUSTOMERS = gql`
  query Customers { customers { id name tier } }
`;

export const PRODUCTS = gql`
  query Products {
    products {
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
      outbox { source status messages maxAttempts oldestAgeSeconds }
      inbox { consumer eventType total last5m lastReceivedAt }
      jobs { jobName status finishedAt affected detail }
    }
  }
`;

export const SIMULATE_PAYMENT = gql`
  mutation SimulatePayment($orderId: ID!, $succeed: Boolean!) {
    simulatePayment(orderId: $orderId, succeed: $succeed) { orderId accepted httpStatus }
  }
`;
