/**
 * React 入口：创建根节点，包上 Apollo Client（GraphQL 请求到 BFF，见 apollo.ts）与 StrictMode（开发期双调用检查副作用）。
 * 参考：createRoot https://react.dev/reference/react-dom/client/createRoot
 *       StrictMode https://react.dev/reference/react/StrictMode
 *       ApolloProvider https://www.apollographql.com/docs/react/get-started
 */
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { ApolloProvider } from '@apollo/client/react';
import { client } from './apollo';
import { App } from './App';
import './styles.css';

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <ApolloProvider client={client}>
      <App />
    </ApolloProvider>
  </StrictMode>,
);
