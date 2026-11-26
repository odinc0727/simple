/**
 * 结构化 JSON 日志（每行一个对象），字段与 Go slog / C / Python 服务保持一致：time level msg service ...
 * 采集方（Loki / OTel Collector）按 JSON 解析，trace_id 字段用于日志 ↔ 链路关联。
 * 参考：OpenTelemetry JS API https://opentelemetry.io/docs/languages/js/
 *       日志与链路关联字段 https://opentelemetry.io/docs/specs/otel/logs/data-model/#trace-context-fields
 */
import { trace } from '@opentelemetry/api';

type Level = 'DEBUG' | 'INFO' | 'WARN' | 'ERROR';

function write(level: Level, msg: string, fields: Record<string, unknown> = {}): void {
  const span = trace.getActiveSpan()?.spanContext();
  const rec: Record<string, unknown> = { time: new Date().toISOString(), level, msg, service: 'bff', ...fields };
  if (span && span.traceId !== '00000000000000000000000000000000') {
    rec.trace_id = span.traceId;
    rec.span_id = span.spanId;
  }
  (level === 'ERROR' || level === 'WARN' ? process.stderr : process.stdout).write(JSON.stringify(rec) + '\n');
}

export const log = {
  info: (m: string, f?: Record<string, unknown>) => write('INFO', m, f),
  warn: (m: string, f?: Record<string, unknown>) => write('WARN', m, f),
  error: (m: string, f?: Record<string, unknown>) => write('ERROR', m, f),
};
