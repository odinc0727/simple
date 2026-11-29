"""
notification —— 订单通知服务（Python 3.15 + asyncio）
=====================================================

职责
----
消费 RabbitMQ 中的 ``order.created`` / ``order.paid`` / ``order.cancelled`` 事件，
“发送”对应通知（演示中只落库 + 打日志），
并通过 ``notification_svc.inbox`` 实现幂等：同一 event_id 只处理一次。

与 Go 服务共用同一套 RabbitMQ 拓扑约定（见 platform/go/amqp.go）：
  交换机 ``simple.events``（topic），死信交换机 ``simple.events.dlx``，
  quorum 队列 + ``x-delivery-limit=5``，失败（basic.reject）超过次数后进入 ``<queue>.dlq``。
  队列参数必须与其他声明方完全一致，否则 RabbitMQ 返回 PRECONDITION_FAILED。

运维端点（:8080）
-----------------
  GET /healthz   存活
  GET /readyz    就绪（数据库连接池可用 + AMQP 连接未关闭 + 未处于停机流程）
  GET /metrics   Prometheus 指标

线程转储：``docker compose exec notification py-spy dump --pid 1``（compose 中已加 SYS_PTRACE）

参考文档
--------
  asyncio TaskGroup：https://docs.python.org/3/library/asyncio-task.html#task-groups
  aio-pika 连接：https://docs.aio-pika.com/apidoc.html#aio_pika.connect（自管重连，原因见 consume()）
  psycopg 异步连接池：https://www.psycopg.org/psycopg3/docs/advanced/pool.html
  prometheus_client：https://prometheus.github.io/client_python/
  OpenTelemetry Python：https://opentelemetry.io/docs/languages/python/instrumentation/
    从消息头提取 W3C traceparent（https://www.w3.org/TR/trace-context/），每条消息一个 consumer span；
    日志自动带 trace_id / span_id，在 Grafana 中与 Tempo 链路互相跳转。
    OTEL_SDK_DISABLED=true 时不导出（仍可提取上下文写日志）。
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import os
import signal
import sys
import time
from dataclasses import dataclass
from typing import Any

import aio_pika
from aio_pika.abc import AbstractConnection, AbstractIncomingMessage
from opentelemetry import propagate, trace
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.trace import SpanKind, Status, StatusCode
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from psycopg_pool import AsyncConnectionPool

# ----------------------------------------------------------------------------
# 配置（环境变量）
# ----------------------------------------------------------------------------
type Json = dict[str, Any]  # PEP 695 类型别名语法（Python 3.12+）

DATABASE_URL = os.getenv(
        "DATABASE_URL",
        "postgresql://notification_svc@postgres:5432/simple?application_name=notification",
)
# 默认值不含密码：密码由 scripts/gen-secrets.py 生成并经环境变量注入（compose .env / K8S Secret）
AMQP_URL = os.getenv("AMQP_URL", "amqp://simple@rabbitmq:5672/")
CONNECT_TIMEOUT = float(os.getenv("AMQP_CONNECT_TIMEOUT_SECONDS", "10"))
HTTP_PORT = int(os.getenv("HTTP_PORT", "8080"))
PREFETCH = int(os.getenv("PREFETCH", "32"))
SHUTDOWN_TIMEOUT = float(os.getenv("SHUTDOWN_TIMEOUT_SECONDS", "15"))

QUEUE = "notification.order-events"
BINDINGS = ("order.created", "order.paid", "order.cancelled")
# 事件类型 → 通知模板
TEMPLATES = {"order.created": "order_created", "order.paid": "order_paid", "order.cancelled": "order_cancelled"}
EVENTS_EXCHANGE = "simple.events"
DLX_EXCHANGE = "simple.events.dlx"


# ----------------------------------------------------------------------------
# 日志：JSON 一行一条，与 Go 服务字段保持一致（time/level/msg/service）
# ----------------------------------------------------------------------------
class JsonFormatter(logging.Formatter):
        def format(self, record: logging.LogRecord) -> str:
                data: Json = {
                        "time": time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(record.created))
                        + f".{int(record.msecs):03d}Z",
                        "level": record.levelname,
                        "msg": record.getMessage(),
                        "service": "notification",
                }
                # 当前 span 的 trace_id / span_id（日志 ↔ 链路关联）
                ctx = trace.get_current_span().get_span_context()
                if ctx.is_valid:
                        data["trace_id"] = format(ctx.trace_id, "032x")
                        data["span_id"] = format(ctx.span_id, "016x")
                data |= getattr(record, "fields", {})
                return json.dumps(data, ensure_ascii=False)


handler = logging.StreamHandler(sys.stdout)
handler.setFormatter(JsonFormatter())
logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO").upper(), handlers=[handler])
log = logging.getLogger("notification")


def info(msg: str, **fields: Any) -> None:
        log.info(msg, extra={"fields": fields})


# ----------------------------------------------------------------------------
# 链路追踪：OTLP/gRPC 导出到 Collector（OTEL_EXPORTER_OTLP_ENDPOINT，标准环境变量）
#   https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/
# ----------------------------------------------------------------------------
def init_tracing() -> TracerProvider | None:
        if os.getenv("OTEL_SDK_DISABLED", "false").lower() == "true":
                return None
        provider = TracerProvider(
                resource=Resource.create({"service.name": "notification", "service.namespace": "simple"})
        )
        provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
        trace.set_tracer_provider(provider)
        return provider


tracer = trace.get_tracer("notification")


# ----------------------------------------------------------------------------
# 指标
# ----------------------------------------------------------------------------
CONSUMED = Counter("notification_events_consumed", "已消费事件数", ["event_type", "result"])
HANDLE_SECONDS = Histogram("notification_handle_seconds", "单条消息处理耗时")
LAG_SECONDS = Histogram(
        "notification_event_lag_seconds",
        "事件从 outbox 写入到被处理的端到端延迟",
        buckets=(0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30),
)


@dataclass(slots=True)
class State:
        pool: AsyncConnectionPool
        amqp: AbstractConnection | None = None
        amqp_ready: bool = False  # 已连接且 consumer 已注册（驱动 /readyz）
        amqp_sessions: int = 0  # 成功建立消费会话的次数（用于重置重连退避）
        draining: bool = False


# ----------------------------------------------------------------------------
# 业务处理
# ----------------------------------------------------------------------------
async def handle(state: State, msg: AbstractIncomingMessage) -> str:
        """处理一条事件，返回 'applied' 或 'duplicate'。抛异常表示需要重投。"""
        event_type = msg.type or msg.routing_key or "unknown"
        event_id = msg.message_id
        if not event_id:
                # 无法做幂等的消息：记录后直接确认，避免毒消息反复重投
                log.error("message without message_id dropped")
                return "dropped"
        body: Json = json.loads(msg.body)

        async with state.pool.connection() as conn, conn.transaction():
                cur = await conn.execute(
                        "INSERT INTO notification_svc.inbox (event_id, event_type) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (event_id, event_type),
                )
                if cur.rowcount == 0:
                        return "duplicate"
                match event_type:  # 结构化模式匹配（PEP 634）
                        case "order.created" | "order.paid" | "order.cancelled":
                                await conn.execute(
                                        """INSERT INTO notification_svc.notifications (order_id, customer_id, channel, template, payload)
                       VALUES (%s, %s, 'email', %s, %s)
                       ON CONFLICT (order_id, template) DO NOTHING""",
                                        (
                                                body["order_id"],
                                                body["customer_id"],
                                                TEMPLATES[event_type],
                                                json.dumps({"total_cents": body.get("total_cents")}),
                                        ),
                                )
                        case _:
                                pass
        info("notification sent", event_id=event_id, event_type=event_type, order_id=body.get("order_id"))
        return "applied"


async def on_message(state: State, msg: AbstractIncomingMessage) -> None:
        event_type = msg.type or msg.routing_key or "unknown"
        started = time.perf_counter()
        # 从消息头提取上游 trace 上下文（order relay 的 producer span），开启 consumer span
        carrier = {k: str(v) for k, v in (msg.headers or {}).items()}
        with tracer.start_as_current_span(
                f"process {event_type}",
                context=propagate.extract(carrier),
                kind=SpanKind.CONSUMER,
                attributes={
                        "messaging.system": "rabbitmq",
                        "messaging.destination.name": QUEUE,
                        "messaging.message.id": msg.message_id or "",
                        "messaging.operation.type": "process",
                },
        ) as span:
                try:
                        result = await asyncio.wait_for(handle(state, msg), timeout=10)
                except Exception as exc:  # noqa: BLE001 —— 任意异常都交给 RabbitMQ 重投 / 死信
                        CONSUMED.labels(event_type, "failed").inc()
                        span.record_exception(exc)
                        span.set_status(Status(StatusCode.ERROR, repr(exc)))
                        # RabbitMQ 4.3+：只有 basic.reject 会增加 delivery-count（nack 不计数 → 毒消息无限重投、到不了 DLQ）
                        #   https://www.rabbitmq.com/docs/quorum-queues#when-is-delivery-count-incremented
                        log.warning(
                                "handler failed, reject for redelivery",
                                extra={
                                        "fields": {
                                                "err": repr(exc),
                                                "event_id": msg.message_id,
                                                "delivery_count": (msg.headers or {}).get("x-delivery-count"),
                                        }
                                },
                        )
                        await msg.reject(requeue=True)
                        return
                finally:
                        HANDLE_SECONDS.observe(time.perf_counter() - started)
                span.set_attribute("simple.result", result)
        CONSUMED.labels(event_type, result).inc()
        if (ms := (msg.headers or {}).get("x-created-at-ms")) is not None:
                LAG_SECONDS.observe(time.time() - int(ms) / 1000)
        await msg.ack()


async def consume(state: State, stop: asyncio.Event) -> None:
        """自管重连循环：连接 → 声明拓扑 → 消费 → 等待（停机 或 连接断开）→ 退避后重来。

        为什么不用 aio_pika.connect_robust：实测 RabbitMQ 重启（docker compose stop/start rabbitmq）后，
        consumer 永久丢失（队列 consumers=0、消息堆积），而 is_closed 仍为 False，/readyz 也一直返回 ok。
        用 ``python -m asyncio pstree 1``（Python 3.14+）定位到根因：broker 启动早期 TCP 已可连接但尚未
        完成 AMQP 握手，aiormq 在 ``FrameReceiver.get_frame`` 上无超时地永久等待。
        因此：普通连接 + 显式重连循环 + 连接超时（CONNECT_TIMEOUT），并用 state.amqp_ready 驱动 /readyz。
        """
        backoff = 1.0
        while not stop.is_set():
                sessions = state.amqp_sessions
                try:
                        await consume_once(state, stop)
                except Exception as exc:  # noqa: BLE001 —— 任何连接 / 声明错误都退避重连
                        if state.amqp_sessions != sessions:
                                backoff = 1.0  # 本轮曾成功消费过：断线后从最小退避重新开始
                        state.amqp_ready = False
                        log.warning(
                                "amqp consumer down, reconnecting",
                                extra={"fields": {"err": repr(exc), "backoff_s": backoff}},
                        )
                        # 退避等待；期间收到停机信号则立即结束（超时 = 正常退避结束）
                        with contextlib.suppress(TimeoutError):
                                await asyncio.wait_for(stop.wait(), timeout=backoff)
                        backoff = min(backoff * 2, 15.0)


async def consume_once(state: State, stop: asyncio.Event) -> None:
        # timeout：覆盖 TCP 建连 + AMQP 握手；外层 asyncio.timeout 兜底
        async with asyncio.timeout(CONNECT_TIMEOUT + 5):
                conn = await aio_pika.connect(
                        AMQP_URL, timeout=CONNECT_TIMEOUT, client_properties={"connection_name": "notification"}
                )
        state.amqp = conn
        closed = asyncio.Event()
        conn.close_callbacks.add(lambda *_: closed.set())
        try:
                channel = await conn.channel()
                await channel.set_qos(prefetch_count=PREFETCH)
                events = await channel.declare_exchange(EVENTS_EXCHANGE, aio_pika.ExchangeType.TOPIC, durable=True)
                dlx = await channel.declare_exchange(DLX_EXCHANGE, aio_pika.ExchangeType.TOPIC, durable=True)
                queue = await channel.declare_queue(
                        QUEUE,
                        durable=True,
                        # x-dead-letter-routing-key=队列名：死信只进自己的 DLQ（原因见 platform/go/amqp.go 文件头）
                        arguments={
                                "x-queue-type": "quorum",
                                "x-delivery-limit": 5,
                                "x-dead-letter-exchange": DLX_EXCHANGE,
                                "x-dead-letter-routing-key": QUEUE,
                        },
                )
                dlq = await channel.declare_queue(QUEUE + ".dlq", durable=True, arguments={"x-queue-type": "quorum"})
                for key in BINDINGS:
                        await queue.bind(events, key)
                await dlq.bind(dlx, QUEUE)

                in_flight: set[asyncio.Task[None]] = set()

                async def dispatch(msg: AbstractIncomingMessage) -> None:
                        # 每条消息一个任务，并发度由 prefetch 控制
                        task = asyncio.create_task(on_message(state, msg))
                        in_flight.add(task)
                        task.add_done_callback(in_flight.discard)

                tag = await queue.consume(dispatch)
                state.amqp_ready = True
                state.amqp_sessions += 1
                info("consuming", queue=QUEUE, prefetch=PREFETCH)

                stop_task = asyncio.create_task(stop.wait())
                closed_task = asyncio.create_task(closed.wait())
                await asyncio.wait({stop_task, closed_task}, return_when=asyncio.FIRST_COMPLETED)
                stop_task.cancel()
                closed_task.cancel()
                if closed.is_set():
                        raise ConnectionError("amqp connection closed")

                # 优雅停机：停止接收 → 等待在途消息 → 关闭连接
                state.amqp_ready = False
                await queue.cancel(tag)
                if in_flight:
                        await asyncio.wait(in_flight, timeout=SHUTDOWN_TIMEOUT)
        finally:
                state.amqp_ready = False
                if not conn.is_closed:
                        await conn.close()


# ----------------------------------------------------------------------------
# 运维 HTTP（极简实现，避免为 3 个端点引入 Web 框架）
# ----------------------------------------------------------------------------
async def ops_http(state: State, stop: asyncio.Event) -> None:
        async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
                try:
                        line = (await asyncio.wait_for(reader.readline(), 5)).decode(errors="replace")
                        path = line.split(" ")[1] if line.count(" ") >= 2 else "/"
                        # 读完并丢弃请求头（运维端点不需要）
                        while (await reader.readline()) not in (b"\r\n", b"\n", b""):
                                pass
                        status, ctype, body = "200 OK", "text/plain", b"ok\n"
                        match path:
                                case "/healthz":
                                        pass
                                case "/readyz":
                                        problems = []
                                        if state.draining:
                                                problems.append("draining")
                                        if not state.amqp_ready:
                                                problems.append("rabbitmq")
                                        try:
                                                async with state.pool.connection(timeout=2) as conn:
                                                        await conn.execute("SELECT 1")
                                        except Exception:  # noqa: BLE001
                                                problems.append("postgres")
                                        if problems:
                                                status, body = (
                                                        "503 Service Unavailable",
                                                        (",".join(problems) + "\n").encode(),
                                                )
                                case "/metrics":
                                        ctype, body = CONTENT_TYPE_LATEST, generate_latest()
                                case _:
                                        status, body = "404 Not Found", b"not found\n"
                        writer.write(
                                f"HTTP/1.1 {status}\r\nContent-Type: {ctype}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode()
                                + body
                        )
                        await writer.drain()
                except Exception as e:  # noqa: BLE001  客户端断开 / 超时：只影响这一次探测，记 debug 日志即可
                        log.debug("ops http request failed: %r", e)
                finally:
                        writer.close()

        server = await asyncio.start_server(serve, "0.0.0.0", HTTP_PORT)
        info("http listening", port=HTTP_PORT)
        async with server:
                await stop.wait()


async def main() -> None:
        provider = init_tracing()
        stop = asyncio.Event()
        loop = asyncio.get_running_loop()

        def on_signal() -> None:
                info("shutdown signal received")
                state.draining = True
                # 先让 /readyz 返回 503 一小段时间，再停止消费
                loop.call_later(2, stop.set)

        # 启动阶段等待数据库就绪（compose / K8S 中依赖可能晚于本服务）。
        # 注意：psycopg_pool 的池 open() 失败后即处于关闭状态、不能再次 open（PoolClosed），
        #   因此每次重试都新建一个池，失败的池显式 close。全部失败则退出，交给编排器重启。
        #   https://www.psycopg.org/psycopg3/docs/api/pool.html#psycopg_pool.AsyncConnectionPool.open
        pool: AsyncConnectionPool | None = None
        for attempt in range(1, 31):
                candidate = AsyncConnectionPool(
                        DATABASE_URL,
                        min_size=2,
                        max_size=10,
                        open=False,
                        kwargs={"options": "-c statement_timeout=5000"},
                )
                try:
                        await candidate.open(wait=True, timeout=5)
                        pool = candidate
                        break
                except Exception as exc:  # noqa: BLE001
                        log.warning("postgres not ready", extra={"fields": {"attempt": attempt, "err": repr(exc)}})
                        await candidate.close(timeout=0.5)  # 释放失败的池，最多等 0.5s，不拖慢下一次重试
                        await asyncio.sleep(min(2**attempt * 0.2, 5))
        if pool is None:
                raise SystemExit("postgres not reachable after 30 attempts")
        state = State(pool=pool)
        for sig in (signal.SIGTERM, signal.SIGINT):
                loop.add_signal_handler(sig, on_signal)

        async with asyncio.TaskGroup() as tg:  # 任一任务异常会取消其他任务（结构化并发）
                tg.create_task(ops_http(state, stop))
                tg.create_task(consume(state, stop))
        await pool.close()
        if provider is not None:
                provider.shutdown()  # flush 剩余 span（BatchSpanProcessor）
        info("shutdown complete")


if __name__ == "__main__":
        asyncio.run(main())
