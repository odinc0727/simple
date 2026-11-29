"""alert_sink 单元测试（标准库 unittest）：webhook 负载展开、过滤查询与 /metrics 计数。

运行：python -m unittest discover -s deploy/alert-sink -v（scripts/ci/unit.sh）
Alertmanager webhook 负载格式：https://prometheus.io/docs/alerting/latest/configuration/#webhook_config
"""

import json
import threading
import unittest
import urllib.request
from http.server import ThreadingHTTPServer

import alert_sink

PAYLOAD = {
        "version": "4",
        "status": "firing",
        "receiver": "alert-sink",
        "alerts": [
                {
                        "status": "firing",
                        "labels": {"alertname": "ServiceDown", "severity": "critical", "service": "risk"},
                        "annotations": {"summary": "risk down"},
                        "startsAt": "2026-11-26T01:05:50.042Z",
                        "endsAt": "0001-01-01T00:00:00Z",
                        "fingerprint": "abc",
                },
                {
                        "status": "resolved",
                        "labels": {"alertname": "DeadLetterQueueNotEmpty", "severity": "warning", "queue": "x.dlq"},
                        "annotations": {"summary": "dlq"},
                        "startsAt": "2026-11-26T01:00:00Z",
                        "endsAt": "2026-11-26T01:01:00Z",
                        "fingerprint": "def",
                },
        ],
}


class AlertSinkTest(unittest.TestCase):
        @classmethod
        def setUpClass(cls) -> None:
                cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), alert_sink.Handler)
                cls.base = f"http://127.0.0.1:{cls.srv.server_address[1]}"
                threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

        @classmethod
        def tearDownClass(cls) -> None:
                cls.srv.shutdown()
                cls.srv.server_close()

        def get(self, path: str) -> bytes:
                with urllib.request.urlopen(self.base + path, timeout=5) as r:
                        return r.read()

        def test_webhook_roundtrip_filter_and_metrics(self) -> None:
                req = urllib.request.Request(self.base + "/alerts", data=json.dumps(PAYLOAD).encode(), method="POST")
                with urllib.request.urlopen(req, timeout=5) as r:
                        self.assertEqual(json.load(r), {"accepted": 2})

                firing = json.loads(self.get("/alerts?alertname=ServiceDown&status=firing"))
                self.assertEqual(len(firing), 1)
                self.assertEqual(firing[0]["labels"]["service"], "risk")
                self.assertEqual(firing[0]["fingerprint"], "abc")
                self.assertEqual(json.loads(self.get("/alerts?alertname=ServiceDown&status=resolved")), [])

                metrics = self.get("/metrics").decode()
                self.assertIn('alert_sink_notifications_total{alertname="ServiceDown",status="firing"} 1', metrics)
                self.assertIn(
                        'alert_sink_notifications_total{alertname="DeadLetterQueueNotEmpty",status="resolved"} 1',
                        metrics,
                )

        def test_bad_json_is_400(self) -> None:
                req = urllib.request.Request(self.base + "/alerts", data=b"{not json", method="POST")
                with self.assertRaises(urllib.error.HTTPError) as cm:
                        urllib.request.urlopen(req, timeout=5)
                self.assertEqual(cm.exception.code, 400)
                cm.exception.close()


if __name__ == "__main__":
        unittest.main()
