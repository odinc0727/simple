"""e2e/drills/ha-drill.py 的 K8S（kind）环境实现：``e2e/drills/ha-drill.py k8s <target>`` 时被导入。

与 compose 版（ha-drill.py 中的 Compose 类）接口相同，差别：
  杀节点   ``kubectl delete pod --grace-period=0 --force``（等价于节点上的容器被 SIGKILL，Pod 对象立即删除）
  恢复     不需要手动恢复：StatefulSet（Redis）/ CNPG Operator / RabbitMQ Operator / Strimzi 自动以同名 Pod 重建，
           restore() 为空操作，wait_healthy() 等同名新 Pod Ready
  主库     CNPG Cluster 的 status.currentPrimary；读写入口 = Service postgres-rw 的 EndpointSlice
  k6       在命名空间 simple 内起一个注入 Istio sidecar 的 Pod（STRICT mTLS 下必须经 sidecar 才能访问 order / bff），
           脚本来自 ConfigMap k6-ha-drill；结束后把逐请求的 http_reqs 点取回本地 k6.json
  指标     重复投递计数从 Prometheus（http://127.0.0.1:19090）查询各 Pod 之和；读取前等待一个抓取周期

文档：
  CNPG 故障转移        https://cloudnative-pg.io/docs/1.30/failover/
  CNPG 实例 Pod 管理   https://cloudnative-pg.io/docs/1.30/instance_manager/
  强制删除 Pod         https://kubernetes.io/docs/tasks/run-application/force-delete-stateful-set-pod/
  EndpointSlice        https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/
  Prometheus HTTP API  https://prometheus.io/docs/prometheus/latest/querying/api/
  Istio 原生 sidecar   https://istio.io/latest/blog/2023/native-sidecars/
"""

from __future__ import annotations

import json
import re
import subprocess
import time
import urllib.parse
import urllib.request
from collections import Counter
from datetime import datetime
from pathlib import Path
from typing import ClassVar

ROOT = Path(__file__).resolve().parents[2]
NS = "simple"
KAFKA_NS = "kafka"
TOPIC = "simple.order-events"
K6_IMAGE = "grafana/k6:2.4.0"  # 与 e2e/loadtest/k8s/k6-job.yaml、compose 的 k6 一致
PROM = "http://127.0.0.1:19090"


def run(cmd: list[str], check: bool = True, timeout: float = 60, stdin: str | None = None) -> str:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=stdin, check=False)
        if check and r.returncode != 0:
                raise RuntimeError(f"{' '.join(cmd)} -> {r.returncode}: {r.stderr.strip()[:500]}")
        return r.stdout


class _K6Pod:
        """把集群内的 k6 Pod 包装成与 subprocess.Popen 相同的 communicate() / returncode 接口。"""

        def __init__(self, k8s: K8s, name: str, out_dir: Path) -> None:
                self.k8s, self.name, self.out_dir, self.returncode = k8s, name, out_dir, None

        def communicate(self, timeout: float) -> tuple[str, str]:
                t0 = time.time()
                rc = ""
                while time.time() - t0 < timeout:
                        rc = self.k8s.kc("exec", self.name, "-c", "k6", "--", "cat", "/out/rc", check=False).strip()
                        if rc:
                                break
                        time.sleep(5)
                # 只取回 http_reqs 指标点（完整 JSON 每个请求约 10 行，按需过滤以减少传输量）
                data = self.k8s.kc(
                        "exec",
                        self.name,
                        "-c",
                        "k6",
                        "--",
                        "grep",
                        '"metric":"http_reqs"',
                        "/out/k6.json",
                        check=False,
                        timeout=120,
                )
                (self.out_dir / "k6.json").write_text(data)
                err = self.k8s.kc("logs", self.name, "-c", "k6", "--tail", "50", check=False)
                self.k8s.kc("delete", "pod", self.name, "--wait=false", check=False)
                self.returncode = int(rc) if rc.isdigit() else -1
                return "", err


class K8s:
        name = "k8s"

        def __init__(self, context: str = "kind-simple") -> None:
                self.k = ["kubectl", "--context", context]
                self.kill_ts: dict[str, float] = {}

        def kc(
                self, *args: str, ns: str = NS, check: bool = True, timeout: float = 60, stdin: str | None = None
        ) -> str:
                return run([*self.k, "-n", ns, *args], check=check, timeout=timeout, stdin=stdin)

        def exec(
                self, pod: str, container: str, *cmd: str, ns: str = NS, timeout: float = 30, check: bool = True
        ) -> str:
                return self.kc("exec", pod, "-c", container, "--", *cmd, ns=ns, timeout=timeout, check=check)

        # -- 通用 --
        @staticmethod
        def _ns(pod: str) -> str:
                return KAFKA_NS if pod.startswith("simple-kafka-") else NS

        def kill(self, pod: str) -> None:
                self.kill_ts[pod] = time.time()
                # Redis 的 PVC 是 local-path，绑定在原 worker 上。只删除 Pod 时 StatefulSet 会在同一节点几秒内拉起原主，
                #   往往快过 cluster-node-timeout（5s），副本来不及提升（演练会出现 switchover=None）。
                #   先 cordon 该 worker，替换 Pod 会一直 Pending，直到 restore 时 uncordon。其它已在跑的 Pod 不受影响。
                #   https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/#taint-based-evictions 之外的主动 cordon：
                #   https://kubernetes.io/docs/concepts/architecture/nodes/#manual-node-administration
                if pod.startswith("redis-"):
                        node = self.kc("get", "pod", pod, "-o", "jsonpath={.spec.nodeName}", check=False).strip()
                        self._cordoned = node
                        if node:
                                run([*self.k, "cordon", node], check=False)
                self.kc("delete", "pod", pod, "--grace-period=0", "--force", ns=self._ns(pod), check=False)

        def restore(self, pod: str) -> None:
                """控制器会自动重建同名 Pod；若 kill 时 cordon 过节点，这里 uncordon 让它重新调度。"""
                node = getattr(self, "_cordoned", None)
                if node:
                        run([*self.k, "uncordon", node], check=False)
                        self._cordoned = None

        def wait_healthy(self, pod: str, timeout: float = 300) -> float:
                t0 = time.time()
                killed = self.kill_ts.get(pod, 0)
                while time.time() - t0 < timeout:
                        out = self.kc("get", "pod", pod, "-o", "json", ns=self._ns(pod), check=False)
                        try:
                                p = json.loads(out)
                                created = datetime.fromisoformat(p["metadata"]["creationTimestamp"]).timestamp()
                                ready = any(
                                        c["type"] == "Ready" and c["status"] == "True"
                                        for c in p["status"].get("conditions", [])
                                )
                                if ready and created >= killed - 1:
                                        return time.time() - t0
                        except (json.JSONDecodeError, KeyError):
                                pass
                        time.sleep(1)
                raise RuntimeError(f"pod {pod} not ready after {timeout}s")

        # -- PostgreSQL（CloudNativePG）--
        def pg_leader(self) -> str | None:
                out = self.kc(
                        "get",
                        "cluster.postgresql.cnpg.io",
                        "postgres",
                        "-o",
                        "jsonpath={.status.currentPrimary}",
                        check=False,
                ).strip()
                return out or None

        def psql(self, sql: str) -> str:
                leader = self.pg_leader()
                if not leader:
                        raise RuntimeError("no PostgreSQL primary")
                return self.exec(
                        leader,
                        "postgres",
                        "psql",
                        "-U",
                        "postgres",
                        "-d",
                        "simple",
                        "-tAX",
                        "-v",
                        "ON_ERROR_STOP=1",
                        "-c",
                        sql,
                ).strip()

        def pg_entry_ok(self, victim: str) -> bool:
                leader = self.pg_leader()
                if not leader or leader == victim:
                        return False
                out = self.kc(
                        "get",
                        "endpointslices",
                        "-l",
                        "kubernetes.io/service-name=postgres-rw",
                        "-o",
                        "json",
                        check=False,
                )
                try:
                        items = json.loads(out)["items"]
                except (json.JSONDecodeError, KeyError):
                        return False
                return any(
                        e.get("targetRef", {}).get("name") == leader and e.get("conditions", {}).get("ready")
                        for s in items
                        for e in (s.get("endpoints") or [])
                )

        # -- Redis（StatefulSet redis，Pod redis-0..5）--
        def redis(self, pod: str, *args: str) -> str:
                return self.exec(
                        pod,
                        "redis",
                        "bash",
                        "-c",
                        'REDISCLI_AUTH="$REDIS_PASSWORD" exec redis-cli "$@"',
                        "redis-cli",
                        *args,
                        check=False,
                )

        def redis_pick_master(self) -> tuple[str, str]:
                by_id, masters = {}, []
                for line in self.redis("redis-0", "cluster", "nodes").splitlines():
                        f = line.split()
                        host = (f[1].split(",")[1] if "," in f[1] else f[1]).split(".")[0]  # FQDN → Pod 名
                        by_id[f[0]] = (host, f[2], f[3])
                        if "master" in f[2] and "fail" not in f[2]:
                                masters.append(f[0])
                for mid in sorted(masters, key=lambda m: by_id[m][0]):
                        replicas = [h for (h, flags, master) in by_id.values() if master == mid and "fail" not in flags]
                        if replicas:
                                return by_id[mid][0], replicas[0]
                raise RuntimeError("no redis master with a replica")

        def redis_recovered(self, victim: str, replica: str) -> bool:
                role = self.redis(replica, "role").split()
                return (
                        bool(role)
                        and role[0] == "master"
                        and "cluster_state:ok" in self.redis(replica, "cluster", "info")
                )

        # -- RabbitMQ（Cluster Operator，Pod rabbitmq-server-0..2，节点名 rabbit@rabbitmq-server-N.rabbitmq-nodes.simple）--
        RMQ: ClassVar[tuple[str, ...]] = ("rabbitmq-server-0", "rabbitmq-server-1", "rabbitmq-server-2")

        def rmq_leaders(self, exclude: str = "") -> dict[str, str]:
                for pod in self.RMQ:
                        if pod == exclude:
                                continue
                        out = self.exec(
                                pod,
                                "rabbitmq",
                                "rabbitmqctl",
                                "-q",
                                "list_queues",
                                "name",
                                "type",
                                "leader",
                                "--formatter",
                                "json",
                                check=False,
                        )
                        try:
                                return {
                                        q["name"]: str(q.get("leader", "")).split("@")[-1].split(".")[0]
                                        for q in json.loads(out)
                                        if q.get("type") == "quorum"
                                }
                        except json.JSONDecodeError:
                                continue
                return {}

        def rmq_pick(self) -> str:
                return Counter(self.rmq_leaders().values()).most_common(1)[0][0]

        def rmq_recovered(self, victim: str) -> bool:
                leaders = self.rmq_leaders(exclude=victim)
                return bool(leaders) and all(v and v != victim for v in leaders.values())

        # -- Kafka（Strimzi，Pod simple-kafka-dual-role-<节点 ID>）--
        def kafka_describe(self, exclude: str = "") -> list[tuple[int, str]]:
                for i in range(3):
                        pod = f"simple-kafka-dual-role-{i}"
                        if pod == exclude:
                                continue
                        out = self.exec(
                                pod,
                                "kafka",
                                "/opt/kafka/bin/kafka-topics.sh",
                                "--bootstrap-server",
                                "localhost:9092",
                                "--describe",
                                "--topic",
                                TOPIC,
                                ns=KAFKA_NS,
                                check=False,
                                timeout=40,
                        )
                        parts = re.findall(r"Partition: (\d+)\s+Leader: (\S+)", out)
                        if parts:
                                return [(int(p), lead) for p, lead in parts]
                return []

        def kafka_pick(self) -> tuple[str, str]:
                bid = Counter(lead for _, lead in self.kafka_describe()).most_common(1)[0][0]
                return f"simple-kafka-dual-role-{bid}", bid

        def kafka_recovered(self, victim: str, bid: str) -> bool:
                parts = self.kafka_describe(exclude=victim)
                return bool(parts) and all(lead not in (bid, "none", "-1") for _, lead in parts)

        # -- 指标（Prometheus）/ k6 --
        METRIC: ClassVar[dict[str, str]] = {
                "inventory": "inventory_events_consumed_total",
                "notification": "notification_events_consumed_total",
                "analytics": "analytics_events_total",
                "order": "order_idempotency_cache_total",
        }

        def settle(self) -> None:
                """等 Prometheus 至少再抓取一次（kubernetes-pods 任务的 scrape_interval 15s）。"""
                time.sleep(35)

        def metrics(self, svc: str) -> str:
                name = self.METRIC[svc]
                q = urllib.parse.quote(f'sum by (result) ({name}{{result="duplicate"}})')
                try:
                        d = json.load(urllib.request.urlopen(f"{PROM}/api/v1/query?query={q}", timeout=10))
                except OSError:
                        return ""
                return "\n".join(
                        f'{name}{{result="duplicate"}} {r["value"][1]}' for r in d.get("data", {}).get("result", [])
                )

        def start_k6(self, run_id: str, rate: int, duration: int, out_dir: Path) -> _K6Pod:
                cm = self.kc(
                        "create",
                        "configmap",
                        "k6-ha-drill",
                        f"--from-file=ha-drill.js={ROOT / 'e2e/loadtest/ha-drill.js'}",
                        "--dry-run=client",
                        "-o",
                        "yaml",
                )
                self.kc("apply", "-f", "-", stdin=cm)
                name = f"k6-drill-{run_id.lower()}"
                script = (
                        f"k6 run --quiet -e RATE={rate} -e DURATION={duration}s -e RUN_ID={run_id} "
                        "-e BASE_URL=http://order:8080 -e BFF_URL=http://bff:4000 --out json=/out/k6.json /scripts/ha-drill.js; "
                        "echo $? > /out/rc; sleep 3600"
                )
                pod = {
                        "apiVersion": "v1",
                        "kind": "Pod",
                        "metadata": {
                                "name": name,
                                "labels": {"app": "k6-drill"},
                                # 注入 sidecar：命名空间 simple 是 STRICT mTLS；原生 sidecar 先于 k6 就绪
                                "annotations": {"sidecar.istio.io/inject": "true"},
                        },
                        "spec": {
                                "restartPolicy": "Never",
                                "containers": [
                                        {
                                                "name": "k6",
                                                "image": K6_IMAGE,
                                                "command": ["sh", "-c", script],
                                                "volumeMounts": [
                                                        {"name": "scripts", "mountPath": "/scripts"},
                                                        {"name": "out", "mountPath": "/out"},
                                                ],
                                                "resources": {"requests": {"cpu": "200m", "memory": "128Mi"}},
                                        }
                                ],
                                "volumes": [
                                        {"name": "scripts", "configMap": {"name": "k6-ha-drill"}},
                                        {"name": "out", "emptyDir": {}},
                                ],
                        },
                }
                self.kc("apply", "-f", "-", stdin=json.dumps(pod))
                self.kc("wait", "pod", name, "--for=condition=Ready", "--timeout=180s", timeout=200)
                return _K6Pod(self, name, out_dir)


__all__ = ["K8s"]
