"""notification 结构化日志的单元测试：JSON 字段与 Go 服务一致，并带上当前 span 的 trace_id / span_id。

在服务镜像内运行（依赖 requirements.txt 中的包）：
  docker run --rm -v "$PWD/services/notification/tests:/app/tests:ro" simple/notification:dev \
    python -m unittest discover -s tests -v
参考：unittest https://docs.python.org/3/library/unittest.html
      OpenTelemetry Python https://opentelemetry.io/docs/languages/python/
"""

from __future__ import annotations

import json
import logging
import unittest

from opentelemetry import trace
from opentelemetry.trace import NonRecordingSpan, SpanContext, TraceFlags

from notification.main import JsonFormatter


def record(msg: str, **fields: object) -> logging.LogRecord:
        r = logging.LogRecord("notification", logging.INFO, __file__, 1, msg, None, None)
        if fields:
                r.fields = fields  # 与 info(msg, **fields) 通过 extra={"fields": ...} 传入的效果相同
        return r


class JsonFormatterTest(unittest.TestCase):
        def test_base_fields(self) -> None:
                data = json.loads(JsonFormatter().format(record("hello 世界", order_id="o-1")))
                self.assertEqual(data["level"], "INFO")
                self.assertEqual(data["msg"], "hello 世界")  # ensure_ascii=False：中文不转义
                self.assertEqual(data["service"], "notification")
                self.assertEqual(data["order_id"], "o-1")
                self.assertRegex(data["time"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
                self.assertNotIn("trace_id", data)  # 没有活动 span 时不输出空的 trace_id

        def test_trace_correlation(self) -> None:
                ctx = SpanContext(
                        trace_id=0x4BF92F3577B34DA6A3CE929D0E0E4736,
                        span_id=0x00F067AA0BA902B7,
                        is_remote=False,
                        trace_flags=TraceFlags(TraceFlags.SAMPLED),
                )
                with trace.use_span(NonRecordingSpan(ctx)):
                        data = json.loads(JsonFormatter().format(record("x")))
                # Loki 中按 trace_id 关联 Tempo：必须是 32 / 16 位小写十六进制（W3C 格式）
                self.assertEqual(data["trace_id"], "4bf92f3577b34da6a3ce929d0e0e4736")
                self.assertEqual(data["span_id"], "00f067aa0ba902b7")


if __name__ == "__main__":
        unittest.main()
