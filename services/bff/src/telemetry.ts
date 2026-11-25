/**
 * OpenTelemetry 链路追踪初始化 —— 必须在业务代码之前加载：
 *   node --import ./dist/telemetry.js dist/index.js
 *
 * - Node SDK：https://opentelemetry.io/docs/languages/js/getting-started/nodejs/
 * - ESM 支持：用 import-in-the-middle 的同步钩子（module.registerHooks，Node 26 起 module.register 已弃用 DEP0205）
 *   https://github.com/open-telemetry/opentelemetry-js/blob/main/doc/esm-support.md
 *   https://github.com/nodejs/import-in-the-middle#synchronous-hooks
 *   https://nodejs.org/api/module.html#moduleregisterhooksoptions
 * - 导出：OTLP/gRPC → OpenTelemetry Collector（OTEL_EXPORTER_OTLP_ENDPOINT，默认 http://otel-collector:4317）
 *   https://opentelemetry.io/docs/specs/otel/protocol/exporter/
 * - 传播：W3C Trace Context（traceparent 头），与 Go / Python / payment-adapter 透传一致
 *   https://www.w3.org/TR/trace-context/
 *
 * 自动埋点：入站 HTTP（GraphQL 请求）、出站 fetch(undici，调用 payment-adapter)、gRPC（order / recommendation）、pg。
 * OTEL_SDK_DISABLED=true 可整体关闭（https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/）。
 */
import { register } from 'import-in-the-middle/register-hooks.mjs';
import { NodeSDK } from '@opentelemetry/sdk-node';
import { OTLPTraceExporter } from '@opentelemetry/exporter-trace-otlp-grpc';
import { HttpInstrumentation } from '@opentelemetry/instrumentation-http';
import { GrpcInstrumentation } from '@opentelemetry/instrumentation-grpc';
import { PgInstrumentation } from '@opentelemetry/instrumentation-pg';
import { UndiciInstrumentation } from '@opentelemetry/instrumentation-undici';
import { resourceFromAttributes } from '@opentelemetry/resources';
import { ATTR_SERVICE_NAME, ATTR_SERVICE_VERSION } from '@opentelemetry/semantic-conventions';

register();

const sdk = new NodeSDK({
  resource: resourceFromAttributes({
    [ATTR_SERVICE_NAME]: process.env.OTEL_SERVICE_NAME ?? 'bff',
    [ATTR_SERVICE_VERSION]: '0.1.0',
  }),
  traceExporter: new OTLPTraceExporter(),
  instrumentations: [
    new HttpInstrumentation({
      // 探针与指标抓取不产生 span，避免噪音
      ignoreIncomingRequestHook: (req) => /^\/(healthz|readyz|metrics)/.test(req.url ?? ''),
    }),
    new UndiciInstrumentation(),
    new GrpcInstrumentation(),
    new PgInstrumentation({ enhancedDatabaseReporting: false }),
  ],
});
sdk.start();

// 停机时 flush 未导出的 span（index.ts 的优雅停机最后也会调用 process.exit）
const shutdown = () => void sdk.shutdown().catch(() => undefined);
process.once('beforeExit', shutdown);
export { sdk };
