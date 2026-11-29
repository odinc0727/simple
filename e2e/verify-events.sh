#!/usr/bin/env bash
# =============================================================================
# 事件契约实测：从运行中的环境导出生产者真实写入 outbox 的事件（order_svc / payment_svc 的 outbox 与归档表），
# 逐条用 contracts/events/schemas 校验（contracts/events/check.py --payloads）。
#   在冒烟之后运行（scripts/ci/compose-smoke.sh），此时至少有 order.created / order.paid / payment.succeeded。
#   只依赖 docker：psql 在 Patroni 主库容器里执行，校验在一次性 python 容器里执行。
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
# shellcheck source=../scripts/lib/compose-ha.sh
source scripts/lib/compose-ha.sh
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT; chmod 755 "$out"
pg_exec psql -U postgres -d simple -X -At -v ON_ERROR_STOP=1 > "$out/payloads.jsonl" <<'SQL'
SELECT json_build_object('event_type', event_type, 'payload', payload)
  FROM (SELECT event_type, payload FROM order_svc.outbox
        UNION ALL SELECT event_type, payload FROM order_svc.outbox_archive
        UNION ALL SELECT event_type, payload FROM payment_svc.outbox
        UNION ALL SELECT event_type, payload FROM payment_svc.outbox_archive) e
 ORDER BY 1::text LIMIT 5000;
SQL
[[ -s "$out/payloads.jsonl" ]] || { echo "no events found (run the smoke tests first)" >&2; exit 1; }
chmod 644 "$out/payloads.jsonl"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$ROOT/contracts/events":/events:ro -v "$out":/in:ro \
  python:3.15.2-slim-trixie sh -euc '
    pip install -q --disable-pip-version-check --user -r /events/requirements.txt >/dev/null 2>&1
    python /events/check.py --payloads /in/payloads.jsonl'
