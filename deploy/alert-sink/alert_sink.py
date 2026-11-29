"""alert-sink：本地可验证的 Alertmanager webhook 接收端（仅标准库，开发 / 演练用）。

Alertmanager 把告警通知 POST 到 /alerts（webhook_config，JSON 负载格式见
https://prometheus.io/docs/alerting/latest/configuration/#webhook_config ）。本服务：
  - 把每条告警打印成一行 JSON 日志（stdout → Loki / docker logs / kubectl logs 可查）；
  - 在内存里保留最近 MAX_EVENTS 条通知，GET /alerts 以 JSON 返回（可加 ?alertname=X&status=firing 过滤），
    供 e2e/drills/alerts-drill.sh 断言 “firing → resolved” 两种状态都真的送达；
  - GET /metrics 暴露 alert_sink_notifications_total{alertname,status}（Prometheus 文本格式，
    https://prometheus.io/docs/instrumenting/exposition_formats/ ）；GET /healthz 存活探针。

运行：python3 alert_sink.py（监听 0.0.0.0:${PORT:-8080}）。
生产环境应替换为真正的通知渠道（邮件 / Slack / PagerDuty / 企业微信等，见 Alertmanager receiver 文档：
https://prometheus.io/docs/alerting/latest/configuration/#receiver-integration-settings ）。
"""

from __future__ import annotations

import collections
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(os.environ.get("PORT", "8080"))
MAX_EVENTS = int(os.environ.get("MAX_EVENTS", "2000"))

_lock = threading.Lock()
_events: collections.deque[dict] = collections.deque(maxlen=MAX_EVENTS)
_counts: collections.Counter[tuple[str, str]] = collections.Counter()


def record(payload: dict) -> int:
        """把一次 webhook 通知展开成逐条告警事件，返回条数。"""
        n = 0
        received = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        for a in payload.get("alerts", []):
                labels = a.get("labels", {})
                ev = {
                        "received_at": received,
                        "receiver": payload.get("receiver"),
                        "status": a.get("status"),  # firing / resolved（单条告警的状态，而非整组）
                        "alertname": labels.get("alertname"),
                        "severity": labels.get("severity"),
                        "labels": labels,
                        "summary": a.get("annotations", {}).get("summary"),
                        "startsAt": a.get("startsAt"),
                        "endsAt": a.get("endsAt"),
                        "fingerprint": a.get("fingerprint"),
                }
                with _lock:
                        _events.append(ev)
                        _counts[(ev["alertname"] or "", ev["status"] or "")] += 1
                print(json.dumps({"msg": "alert", **ev}, ensure_ascii=False), flush=True)
                n += 1
        return n


class Handler(BaseHTTPRequestHandler):
        server_version = "alert-sink/1"

        def _send(self, code: int, body: bytes, ctype: str = "application/json") -> None:
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        def do_POST(self) -> None:
                if urlparse(self.path).path != "/alerts":
                        self._send(404, b'{"error":"not found"}')
                        return
                try:
                        length = int(self.headers.get("Content-Length", "0"))
                        payload = json.loads(self.rfile.read(length) or b"{}")
                except (ValueError, json.JSONDecodeError) as e:
                        self._send(400, json.dumps({"error": str(e)}).encode())
                        return
                n = record(payload)
                self._send(200, json.dumps({"accepted": n}).encode())

        def do_GET(self) -> None:
                u = urlparse(self.path)
                if u.path == "/healthz":
                        self._send(200, b"ok\n", "text/plain")
                elif u.path == "/alerts":
                        q = {k: v[0] for k, v in parse_qs(u.query).items()}
                        with _lock:
                                evs = [e for e in _events if all(e.get(k) == v for k, v in q.items())]
                        self._send(200, json.dumps(evs, ensure_ascii=False).encode())
                elif u.path == "/metrics":
                        lines = [
                                "# HELP alert_sink_notifications_total Alerts received from Alertmanager, by alertname and status.",
                                "# TYPE alert_sink_notifications_total counter",
                        ]
                        with _lock:
                                for (name, status), c in sorted(_counts.items()):
                                        lines.append(
                                                f'alert_sink_notifications_total{{alertname="{name}",status="{status}"}} {c}'
                                        )
                        self._send(200, ("\n".join(lines) + "\n").encode(), "text/plain; version=0.0.4")
                else:
                        self._send(404, b'{"error":"not found"}')

        def log_message(self, fmt: str, *args: object) -> None:  # 访问日志太吵：只保留上面的告警日志
                pass


def main() -> None:
        srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
        print(json.dumps({"msg": "alert-sink listening", "port": PORT}), file=sys.stderr, flush=True)
        srv.serve_forever()


if __name__ == "__main__":
        main()
