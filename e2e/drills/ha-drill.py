#!/usr/bin/env python3
"""高可用故障演练：在持续 k6 负载下依次“硬杀”（SIGKILL）各集群的一个关键节点，测量切换耗时、失败请求数、消息丢失 / 重复。

用法::

    e2e/drills/ha-drill.py compose all          # 依次演练 pg redis rabbitmq kafka（每项约 3 分钟）
    e2e/drills/ha-drill.py k8s pg --rate 20     # 只演练 K8S 的 PostgreSQL 主库
    参数：--rate 每秒请求数（默认 20）  --duration 每项负载时长秒（默认 120）
          --kill-at 负载开始后多少秒杀节点（默认 30）  --restore-after 杀掉后多少秒恢复该节点（默认 45）

每一项的流程：
  1. 后台启动 k6（e2e/loadtest/ha-drill.js：80% 下单写路径 + 20% BFF 商品查询读路径，每个下单带唯一 Idempotency-Key，请求超时 5s），
     ``--out json`` 逐请求记录状态码与时间。
  2. kill-at 秒时选出受害节点并杀掉：pg = 当前主库；redis = 一个主节点；rabbitmq = 持有最多 quorum 队列 leader 的节点；
     kafka = 持有最多分区 leader 的 broker。compose 用 ``docker kill``（SIGKILL），K8S 用 ``kubectl delete pod --grace-period=0 --force``。
  3. 每 0.5s 检查一次组件层面的恢复条件，得到“切换耗时”：
       pg       新主库被选出且读写入口（HAProxy / Service postgres-rw）指向它
       redis    被杀主节点的副本已提升为主、cluster_state:ok
       rabbitmq 所有 quorum 队列的 leader 都已迁到其它节点
       kafka    主题 simple.order-events 所有分区都有在线的 leader（且不是被杀的 broker）
  4. restore-after 秒后恢复被杀节点（compose ``docker start``；K8S 由 StatefulSet / Operator 自动重建）。
  5. k6 结束后等待链路排空（outbox 已投递、Kafka 已投递、各消费者 inbox 已追上），然后对账：
       失败请求   k6 中非预期状态（预期 201 / 429；BFF 预期 200）的请求数，以及首个 / 最后一个失败相对杀节点时刻的时间
       订单       数据库中本次演练（Idempotency-Key 前缀）的订单数 vs k6 收到 201 的数量（多出来的 = 已提交但客户端没收到响应）
       丢失       order.created outbox 事件中：未投递到 RabbitMQ、未投递到 Kafka、inventory / notification / analytics 的 inbox 中缺失的数量
       重复       各消费者 ``*_consumed_total{result="duplicate"}`` 计数的增量（重复投递被 inbox 去重的次数；业务效果不重复）

结果打印为 Markdown 表格行，并追加到 diagnostics/out/ha-drill-<env>.md（不提交；整理后写入 docs/runbooks/ha-failover.md）。
只依赖 Python 标准库与 docker / kubectl 命令。

文档：
  k6 JSON 输出   https://grafana.com/docs/k6/latest/results-output/real-time/json/
  Patroni REST   https://patroni.readthedocs.io/en/latest/rest_api.html
  CloudNativePG  https://cloudnative-pg.io/docs/1.30/failover/
  Redis 集群故障转移 https://redis.io/docs/latest/operate/oss_and_stack/reference/cluster-spec/#replica-election-and-promotion
  RabbitMQ quorum 队列 https://www.rabbitmq.com/docs/quorum-queues#leader-election
  Kafka 副本     https://kafka.apache.org/documentation/#replication
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from collections import Counter
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "diagnostics" / "out"
TOPIC = "simple.order-events"


def run(cmd: list[str], check: bool = True, timeout: float = 60, stdin: str | None = None) -> str:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=stdin, check=False)
        if check and r.returncode != 0:
                raise RuntimeError(f"{' '.join(cmd)} -> {r.returncode}: {r.stderr.strip()[:500]}")
        return r.stdout


def log(msg: str) -> None:
        print(f"[{datetime.now().strftime('%H:%M:%S')}] {msg}", flush=True)


# ---------------------------------------------------------------------------
# 环境抽象：compose 与 K8S 各自实现 “找受害者 / 杀 / 判断恢复 / 恢复 / SQL / 指标 / 运行 k6”
# ---------------------------------------------------------------------------
class Compose:
        name = "compose"

        def __init__(self) -> None:
                self.dc = [
                        "docker",
                        "compose",
                        "-f",
                        str(ROOT / "deploy/compose/compose.yaml"),
                        "--env-file",
                        str(ROOT / "deploy/compose/.env"),
                ]
                env = dict(
                        line.split("=", 1)
                        for line in (ROOT / "deploy/compose/.env").read_text().splitlines()
                        if "=" in line and not line.startswith("#")
                )
                self.redis_pw = env.get("REDIS_PASSWORD", "")

        # -- 通用 --
        def exec(self, svc: str, *cmd: str, timeout: float = 30, check: bool = True) -> str:
                return run([*self.dc, "exec", "-T", svc, *cmd], timeout=timeout, check=check)

        def running(self, svc: str) -> bool:
                return svc in run([*self.dc, "ps", "--status", "running", "--services"], check=False).split()

        def kill(self, svc: str) -> None:
                run([*self.dc, "kill", "-s", "SIGKILL", svc])

        def restore(self, svc: str) -> None:
                run([*self.dc, "start", svc], timeout=120)

        def wait_healthy(self, svc: str, timeout: float = 240) -> float:
                t0 = time.time()
                cid = run([*self.dc, "ps", "-q", svc]).strip()
                while time.time() - t0 < timeout:
                        st = run(["docker", "inspect", "-f", "{{.State.Health.Status}}", cid], check=False).strip()
                        if st == "healthy":
                                return time.time() - t0
                        time.sleep(1)
                raise RuntimeError(f"{svc} not healthy after {timeout}s")

        # -- PostgreSQL（Patroni）--
        def pg_leader(self) -> str | None:
                for n in ("pg-0", "pg-1", "pg-2"):
                        if not self.running(n):
                                continue
                        r = subprocess.run(
                                [
                                        *self.dc,
                                        "exec",
                                        "-T",
                                        n,
                                        "curl",
                                        "-fs",
                                        "-o",
                                        "/dev/null",
                                        "-m",
                                        "2",
                                        "http://localhost:8008/primary",
                                ],
                                capture_output=True,
                                timeout=15,
                                check=False,
                        )
                        if r.returncode == 0:
                                return n
                return None

        def psql(self, sql: str) -> str:
                leader = self.pg_leader()
                if not leader:
                        raise RuntimeError("no PostgreSQL leader")
                return self.exec(
                        leader, "psql", "-U", "postgres", "-d", "simple", "-tAX", "-v", "ON_ERROR_STOP=1", "-c", sql
                ).strip()

        def pg_entry_ok(self, victim: str) -> bool:
                leader = self.pg_leader()
                if not leader or leader == victim:
                        return False
                stats = run(["curl", "-fs", "-m", "2", "http://127.0.0.1:8404/stats;csv"], check=False)
                return any(line.startswith(f"postgres-rw,{leader},") and ",UP," in line for line in stats.splitlines())

        # -- Redis --
        def redis(self, node: str, *args: str) -> str:
                return self.exec(
                        node,
                        "sh",
                        "-c",
                        'REDISCLI_AUTH="$REDIS_PASSWORD" exec redis-cli "$@"',
                        "redis-cli",
                        *args,
                        check=False,
                )

        def redis_pick_master(self) -> tuple[str, str]:
                """返回 (受害主节点, 它的副本节点)。"""
                nodes = self.redis("redis-0", "cluster", "nodes")
                by_id, masters = {}, []
                for line in nodes.splitlines():
                        f = line.split()
                        host = f[1].split(",")[1] if "," in f[1] else f[1]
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
                info = self.redis(replica, "cluster", "info")
                return bool(role) and role[0] == "master" and "cluster_state:ok" in info

        # -- RabbitMQ --
        def rmq_any(self, exclude: str = "") -> str:
                for n in ("rabbitmq-0", "rabbitmq-1", "rabbitmq-2"):
                        if n != exclude and self.running(n):
                                return n
                raise RuntimeError("no rabbitmq node")

        def rmq_leaders(self, exclude: str = "") -> dict[str, str]:
                out = self.exec(
                        self.rmq_any(exclude),
                        "rabbitmqctl",
                        "-q",
                        "list_queues",
                        "name",
                        "type",
                        "leader",
                        "--formatter",
                        "json",
                        timeout=30,
                        check=False,
                )
                try:
                        return {
                                q["name"]: str(q.get("leader", ""))
                                for q in json.loads(out)
                                if q.get("type") == "quorum"
                        }
                except json.JSONDecodeError:
                        return {}

        def rmq_pick(self) -> str:
                c = Counter(v.split("@")[-1] for v in self.rmq_leaders().values())
                return c.most_common(1)[0][0]

        def rmq_recovered(self, victim: str) -> bool:
                leaders = self.rmq_leaders(exclude=victim)
                return bool(leaders) and all(v and not v.endswith("@" + victim) for v in leaders.values())

        # -- Kafka --
        def kafka_describe(self, exclude: str = "") -> list[tuple[int, str]]:
                for n in ("kafka-1", "kafka-2", "kafka-3"):
                        if n == exclude or not self.running(n):
                                continue
                        out = self.exec(
                                n,
                                "/opt/kafka/bin/kafka-topics.sh",
                                "--bootstrap-server",
                                "localhost:9092",
                                "--describe",
                                "--topic",
                                TOPIC,
                                check=False,
                                timeout=40,
                        )
                        parts = re.findall(r"Partition: (\d+)\s+Leader: (\S+)", out)
                        if parts:
                                return [(int(p), lead) for p, lead in parts]
                return []

        def kafka_pick(self) -> tuple[str, str]:
                c = Counter(lead for _, lead in self.kafka_describe())
                bid = c.most_common(1)[0][0]
                return f"kafka-{bid}", bid

        def kafka_recovered(self, victim: str, bid: str) -> bool:
                parts = self.kafka_describe(exclude=victim)
                return bool(parts) and all(lead not in (bid, "none", "-1") for _, lead in parts)

        # -- 指标 / k6 --
        def metrics(self, svc: str) -> str:
                port = {"inventory": 8082, "notification": 8083, "analytics": 8086, "order": 8081}[svc]
                try:
                        return urllib.request.urlopen(f"http://127.0.0.1:{port}/metrics", timeout=5).read().decode()
                except OSError:
                        return ""

        def start_k6(self, run_id: str, rate: int, duration: int, out_dir: Path) -> subprocess.Popen:
                return subprocess.Popen(
                        [
                                *self.dc,
                                "--profile",
                                "load",
                                "run",
                                "--rm",
                                "-v",
                                f"{out_dir}:/out",
                                "-e",
                                f"RATE={rate}",
                                "-e",
                                f"DURATION={duration}s",
                                "-e",
                                f"RUN_ID={run_id}",
                                "-e",
                                "BFF_URL=http://bff:4000",
                                "k6",
                                "run",
                                "--quiet",
                                "--out",
                                "json=/out/k6.json",
                                "/scripts/ha-drill.js",
                        ],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.PIPE,
                        text=True,
                )


# ---------------------------------------------------------------------------
# 指标 / 对账
# ---------------------------------------------------------------------------
DUP_METRICS = {
        "inventory": r'inventory_events_consumed_total\{[^}]*result="duplicate"[^}]*\}\s+([0-9.e+]+)',
        "notification": r'notification_events_consumed_total\{[^}]*result="duplicate"[^}]*\}\s+([0-9.e+]+)',
        "analytics": r'analytics_events_total\{[^}]*result="duplicate"[^}]*\}\s+([0-9.e+]+)',
}


def dup_counts(env) -> dict[str, float]:
        out = {}
        for svc, rx in DUP_METRICS.items():
                out[svc] = sum(float(v) for v in re.findall(rx, env.metrics(svc)))
        return out


def reconcile_sql(run_id: str) -> str:
        return f"""
WITH o AS (SELECT id FROM order_svc.orders WHERE idempotency_key LIKE 'drill-{run_id}-%'),
ev AS (SELECT ob.id, ob.status, ob.kafka_published_at FROM order_svc.outbox ob JOIN o ON ob.aggregate_id = o.id
        WHERE ob.event_type = 'order.created')
SELECT (SELECT count(*) FROM o) || '|' || (SELECT count(*) FROM ev) || '|' ||
       (SELECT count(*) FROM ev WHERE status <> 'published') || '|' ||
       (SELECT count(*) FROM ev WHERE kafka_published_at IS NULL) || '|' ||
       (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM inventory_svc.inbox i WHERE i.event_id = ev.id)) || '|' ||
       (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM notification_svc.inbox i WHERE i.event_id = ev.id)) || '|' ||
       (SELECT count(*) FROM ev WHERE NOT EXISTS (SELECT 1 FROM analytics_svc.inbox i WHERE i.event_id = ev.id))"""


def parse_k6(path: Path, kill_ts: float) -> dict:
        ok = Counter()
        failed: list[tuple[float, str, str]] = []
        created = 0
        for line in path.open():
                if '"metric":"http_reqs"' not in line or '"type":"Point"' not in line:
                        continue
                d = json.loads(line)["data"]
                tags = d.get("tags", {})
                ts = datetime.fromisoformat(d["time"]).timestamp()
                kind, status = tags.get("kind", "?"), tags.get("status", "?")
                expected = tags.get("expected_response") == "true"
                if kind == "write" and status == "201":
                        created += 1
                if expected:
                        ok[kind] += 1
                else:
                        failed.append((ts - kill_ts, kind, status))
        fw = [f for f in failed if f[1] == "write"]
        fr = [f for f in failed if f[1] == "read"]
        return {
                "ok": dict(ok),
                "created": created,
                "failed_write": len(fw),
                "failed_read": len(fr),
                "fail_status": dict(Counter(s for _, _, s in failed)),
                "fail_window": (round(min(f[0] for f in failed), 1), round(max(f[0] for f in failed), 1))
                if failed
                else None,
        }


# ---------------------------------------------------------------------------
# 单项演练
# ---------------------------------------------------------------------------
def drill(env, target: str, rate: int, duration: int, kill_at: int, restore_after: int) -> dict:
        run_id = f"{target}{int(time.time())}"
        out_dir = OUT / f"ha-drill-{env.name}-{run_id}"
        out_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(out_dir, 0o777)  # k6 容器以非 root 用户写入
        dup_before = dup_counts(env)
        log(f"[{target}] start k6 rate={rate}/s duration={duration}s run_id={run_id}")
        k6 = env.start_k6(run_id, rate, duration, out_dir)
        time.sleep(kill_at)

        # 选受害者 + 杀
        extra = None
        if target == "pg":
                victim = env.pg_leader()
        elif target == "redis":
                victim, extra = env.redis_pick_master()
        elif target == "rabbitmq":
                victim = env.rmq_pick()
        elif target == "kafka":
                victim, extra = env.kafka_pick()
        else:
                raise ValueError(target)
        log(f"[{target}] kill {victim}" + (f" (replica/broker id {extra})" if extra else ""))
        kill_ts = time.time()
        env.kill(victim)

        # 组件层面的恢复
        recovered = None
        while time.time() - kill_ts < restore_after + 60:
                try:
                        ok = {
                                "pg": lambda: env.pg_entry_ok(victim),
                                "redis": lambda: env.redis_recovered(victim, extra),
                                "rabbitmq": lambda: env.rmq_recovered(victim),
                                "kafka": lambda: env.kafka_recovered(victim, extra),
                        }[target]()
                except (RuntimeError, subprocess.TimeoutExpired):
                        ok = False
                if ok:
                        recovered = time.time() - kill_ts
                        break
                time.sleep(0.5)
        log(f"[{target}] component switchover: {round(recovered, 1) if recovered else None} s")
        new_leader = env.pg_leader() if target == "pg" else None

        # 恢复被杀节点
        time.sleep(max(0, restore_after - (time.time() - kill_ts)))
        log(f"[{target}] restore {victim}")
        env.restore(victim)
        rejoin = env.wait_healthy(victim)
        log(f"[{target}] {victim} healthy again after {rejoin:.0f}s")

        _, err = k6.communicate(timeout=duration + 300)
        if k6.returncode not in (0, 99):
                log(f"[{target}] k6 exit {k6.returncode}: {err[-500:]}")
        k6res = parse_k6(out_dir / "k6.json", kill_ts)

        # 排空后对账
        rec = None
        for _ in range(60):
                try:
                        rec = [int(x) for x in env.psql(reconcile_sql(run_id)).split("|")]
                except (RuntimeError, subprocess.TimeoutExpired, ValueError):
                        rec = None
                if rec and all(v == 0 for v in rec[2:]):
                        break
                time.sleep(3)
        getattr(env, "settle", lambda: None)()  # K8S：等 Prometheus 抓到最新计数
        dup_after = dup_counts(env)
        res = {
                "env": env.name,
                "target": target,
                "victim": victim,
                "new_leader": new_leader,
                "run_id": run_id,
                "switchover_s": recovered and round(recovered, 1),
                "rejoin_s": round(rejoin),
                **k6res,
                "orders_db": rec and rec[0],
                "events": rec and rec[1],
                "not_published_rabbitmq": rec and rec[2],
                "not_published_kafka": rec and rec[3],
                "missing_inventory": rec and rec[4],
                "missing_notification": rec and rec[5],
                "missing_analytics": rec and rec[6],
                "dup_deliveries": {k: round(dup_after[k] - dup_before.get(k, 0)) for k in dup_after},
        }
        (out_dir / "result.json").write_text(json.dumps(res, ensure_ascii=False, indent=1))
        return res


def md_row(r: dict) -> str:
        fw = r["fail_window"]
        return (
                f"| {r['env']} | {r['target']} | {r['victim']}{' → ' + r['new_leader'] if r.get('new_leader') else ''} | "
                f"{r['switchover_s']} s | {r['ok'].get('write', 0)}+{r['failed_write']} / {r['ok'].get('read', 0)}+{r['failed_read']} | "
                f"{r['failed_write']} / {r['failed_read']} {r['fail_status'] or ''} | "
                f"{f'+{fw[0]}s … +{fw[1]}s' if fw else '—'} | {r['orders_db']} / {r['created']} | "
                f"{r['not_published_rabbitmq']}/{r['not_published_kafka']} | "
                f"{r['missing_inventory']}/{r['missing_notification']}/{r['missing_analytics']} | "
                f"{r['dup_deliveries']['inventory']}/{r['dup_deliveries']['notification']}/{r['dup_deliveries']['analytics']} |"
        )


HEADER = (
        "| 环境 | 组件 | 被杀节点 | 组件切换耗时 | 请求 写(成功+失败) / 读 | 失败 写 / 读 {状态码} | 失败时间窗（相对杀节点） | "
        "订单 DB / k6 收到 201 | 未投递 RabbitMQ/Kafka | 缺失 inventory/notification/analytics | 重复投递(被去重) inv/notif/analytics |\n"
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
)


def main() -> int:
        ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
        ap.add_argument("env", choices=["compose", "k8s"])
        ap.add_argument("target", choices=["pg", "redis", "rabbitmq", "kafka", "all"])
        ap.add_argument("--rate", type=int, default=20)
        ap.add_argument("--duration", type=int, default=120)
        ap.add_argument("--kill-at", type=int, default=30)
        ap.add_argument("--restore-after", type=int, default=45)
        a = ap.parse_args()
        if a.env == "k8s":
                from importlib import import_module  # K8S 实现在同目录 ha_drill_k8s.py

                sys.path.insert(0, str(Path(__file__).parent))
                env = import_module("ha_drill_k8s").K8s()
        else:
                env = Compose()
        targets = ["pg", "redis", "rabbitmq", "kafka"] if a.target == "all" else [a.target]
        OUT.mkdir(parents=True, exist_ok=True)
        rows = []
        for t in targets:
                r = drill(env, t, a.rate, a.duration, a.kill_at, a.restore_after)
                rows.append(md_row(r))
                print(json.dumps(r, ensure_ascii=False))
                time.sleep(10)
        table = HEADER + "\n" + "\n".join(rows)
        print("\n" + table)
        with (OUT / f"ha-drill-{env.name}.md").open("a") as f:
                f.write(f"\n### {datetime.now().strftime('%Y-%m-%d %H:%M')} UTC+8  rate={a.rate}/s\n\n{table}\n")
        return 0


if __name__ == "__main__":
        sys.exit(main())
