/**
 * Vite 配置：https://vite.dev/config/
 * 开发时把 /graphql 代理到 BFF（默认 http://localhost:4000），与生产 nginx 的反向代理行为一致，
 * 前端代码因此始终使用同源相对路径 /graphql（无需 CORS）。
 */
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  server: {
    proxy: { '/graphql': process.env.BFF_URL ?? 'http://localhost:4000' },
  },
  build: { sourcemap: true },
});
