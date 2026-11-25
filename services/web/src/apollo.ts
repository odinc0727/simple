/**
 * Apollo Client 4 初始化：https://www.apollographql.com/docs/react/get-started
 *   - HttpLink 指向同源 /graphql（nginx / Vite 代理到 BFF）
 *   - 当前客户通过 x-customer-id 头传给 BFF（演示用；生产由网关校验 JWT 后注入）
 *   - RetryLink：网络错误时指数退避重试（mutation 携带幂等键，因此重试安全）
 *     https://www.apollographql.com/docs/react/api/link/apollo-link-retry
 */
import { ApolloClient, ApolloLink, HttpLink, InMemoryCache } from '@apollo/client';
import { RetryLink } from '@apollo/client/link/retry';

let customerId = localStorage.getItem('customerId') ?? '';
export const getCustomerId = () => customerId;
export function setCustomerId(id: string): void {
  customerId = id;
  localStorage.setItem('customerId', id);
}

const http = new HttpLink({
  uri: '/graphql',
  fetch: (uri, init) =>
    fetch(uri, { ...init, headers: { ...(init?.headers as Record<string, string>), 'x-customer-id': customerId } }),
});

const retry = new RetryLink({
  delay: { initial: 200, max: 2000, jitter: true },
  attempts: { max: 3, retryIf: (error) => !!error && !('result' in (error as object)) },
});

export const client = new ApolloClient({
  link: ApolloLink.from([retry, http]),
  cache: new InMemoryCache(),
});
