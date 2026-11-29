"""异步事件契约校验（contracts/ci.sh 与 scripts/ci/compose-smoke.sh 调用）。

    python contracts/events/check.py                       # 样例自检：每个 schema 合法、对应样例通过、反例被拒
    python contracts/events/check.py --payloads out.jsonl  # 校验真实负载：每行 {"event_type": ..., "payload": {...}}

规则：
  - 每个 schemas/<event_type>.schema.json 必须有 examples/<event_type>.json，且样例通过校验；
  - 反例自检：删掉任一 required 字段后必须校验失败（防止 schema 写成“什么都放行”）；
  - --payloads：事件类型没有 schema 视为失败（生产者发了未登记的事件）。
兼容性约定（与 proto 相同）：只加可选字段；不删字段、不改类型；schema 允许额外字段（additionalProperties: true），
  因此生产者先加字段、消费者后用，互不阻塞。JSON Schema 2020-12：https://json-schema.org/draft/2020-12
"""

import argparse
import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator, FormatChecker

HERE = Path(__file__).resolve().parent


def load_validators() -> dict[str, Draft202012Validator]:
        out = {}
        for f in sorted((HERE / "schemas").glob("*.schema.json")):
                schema = json.loads(f.read_text(encoding="utf-8"))
                Draft202012Validator.check_schema(schema)
                out[f.name.removesuffix(".schema.json")] = Draft202012Validator(schema, format_checker=FormatChecker())
        return out


def errors(v: Draft202012Validator, doc: object) -> list[str]:
        return [f"{'/'.join(map(str, e.absolute_path)) or '<root>'}: {e.message}" for e in v.iter_errors(doc)]


def self_check(vs: dict[str, Draft202012Validator]) -> int:
        bad = 0
        for name, v in vs.items():
                ex = HERE / "examples" / f"{name}.json"
                if not ex.exists():
                        print(f"FAIL {name}: missing examples/{name}.json")
                        bad += 1
                        continue
                doc = json.loads(ex.read_text(encoding="utf-8"))
                if errs := errors(v, doc):
                        print(f"FAIL {name}: example invalid: {errs}")
                        bad += 1
                for field in v.schema.get("required", []):
                        broken = {k: x for k, x in doc.items() if k != field}
                        if not errors(v, broken):
                                print(f"FAIL {name}: example without '{field}' still validates")
                                bad += 1
                print(f"ok   {name}")
        return bad


def check_payloads(vs: dict[str, Draft202012Validator], path: Path) -> int:
        bad = n = 0
        seen: dict[str, int] = {}
        for line in path.read_text(encoding="utf-8").splitlines():
                if not line.strip():
                        continue
                rec = json.loads(line)
                n += 1
                et = rec["event_type"]
                seen[et] = seen.get(et, 0) + 1
                v = vs.get(et)
                if v is None:
                        print(f"FAIL {et}: no schema in contracts/events/schemas")
                        bad += 1
                elif errs := errors(v, rec["payload"]):
                        print(f"FAIL {et}: {errs}")
                        bad += 1
        print(f"payloads: {n} checked {dict(sorted(seen.items()))}, {bad} invalid")
        return bad


def main() -> int:
        ap = argparse.ArgumentParser()
        ap.add_argument("--payloads", type=Path)
        a = ap.parse_args()
        vs = load_validators()
        bad = check_payloads(vs, a.payloads) if a.payloads else self_check(vs)
        print("EVENTS OK" if not bad else "EVENTS FAILED")
        return 1 if bad else 0


if __name__ == "__main__":
        sys.exit(main())
