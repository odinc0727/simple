#!/usr/bin/env bash
# =============================================================================
# 告警配置校验（本地与 CI 共用；只依赖 docker）
#   1. promtool check rules / test rules：K8S 与 compose 两份平台规则文件 + 各服务自有规则
#      （services/<name>/deploy/alerts.{k8s,compose}.yml 及其 .test.yml）的语法与单元测试
#        https://prometheus.io/docs/prometheus/latest/command-line/promtool/
#   2. promtool check config：compose 的 prometheus.yml（含规则文件引用）
#   3. amtool check-config：compose 的 alertmanager.yml，以及 K8S Helm values 中的 alertmanager.config
#        https://prometheus.io/docs/alerting/latest/configuration/
#   4. 同步检查（平台 + 服务规则合并后）：compose 的每个分组在 K8S 中都有同名分组，且告警名集合完全一致；
#      同一环境内告警名不重复（服务规则不能和平台规则同名）
#   5. 每条告警的 annotations.runbook 锚点都在 docs/runbooks/alerts.md 中存在
# =============================================================================
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
PROM=prom/prometheus:v3.16.0
AM=prom/alertmanager:v0.35.1
U=(--user "$(id -u):$(id -g)")
step() { printf '\n==> %s\n' "$*"; }
promtool() { docker run --rm "${U[@]}" -v "$ROOT":/w -w "/w/$1" --entrypoint promtool "$PROM" "${@:2}"; }

step "promtool check rules + test rules (K8S)"
promtool deploy/k8s/monitoring check rules alerts.yml
promtool deploy/k8s/monitoring test rules alerts.test.yml

step "promtool check rules + test rules (services/*/deploy/alerts.*.yml)"
for f in services/*/deploy/alerts.k8s.yml services/*/deploy/alerts.compose.yml; do
  [[ -f "$f" ]] || continue
  d="$(dirname "$f")"; b="$(basename "$f" .yml)"
  promtool "$d" check rules "$b.yml"
  [[ -f "$d/$b.test.yml" ]] || { echo "FAIL $f 没有单测 $b.test.yml"; exit 1; }
  promtool "$d" test rules "$b.test.yml"
done

step "promtool check config + test rules (compose)"
# 挂载到容器内 /etc/prometheus：prometheus.yml 中 rule_files 用的是容器内绝对路径
#   服务规则按 compose.yaml 的方式挂到 /etc/prometheus/services/<name>.yml（rule_files 通配）
svc_mounts=()
for f in services/*/deploy/alerts.compose.yml; do
  [[ -f "$f" ]] && svc_mounts+=(-v "$ROOT/$f:/etc/prometheus/services/$(basename "$(dirname "$(dirname "$f")")").yml:ro")
done
#   与 compose.yaml 一样逐个文件挂载（整个目录只读挂载后无法在其下再建 services/ 挂载点）
docker run --rm "${U[@]}" -v "$ROOT/deploy/compose/prometheus/prometheus.yml":/etc/prometheus/prometheus.yml:ro \
  -v "$ROOT/deploy/compose/prometheus/alerts.yml":/etc/prometheus/alerts.yml:ro "${svc_mounts[@]}" --entrypoint promtool "$PROM" \
  check config /etc/prometheus/prometheus.yml
promtool deploy/compose/prometheus test rules alerts.test.yml

step "amtool check-config (compose + K8S Helm values)"
docker run --rm "${U[@]}" -v "$ROOT":/w --entrypoint amtool "$AM" check-config /w/deploy/compose/alertmanager/alertmanager.yml
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT; chmod 755 "$tmp"
# 从 values.yaml 取出 alertmanager.config（PyYAML 在一次性容器里安装，宿主机无需 Python 依赖）
docker run --rm -v "$ROOT/deploy/k8s/prometheus":/in:ro -v "$tmp":/out python:3.15.2-slim-trixie sh -c \
  'pip install -q --disable-pip-version-check --root-user-action=ignore pyyaml==6.0.4 >/dev/null 2>&1 &&
   python -c "import yaml; v=yaml.safe_load(open(\"/in/values.yaml\")); yaml.safe_dump(v[\"alertmanager\"][\"config\"], open(\"/out/am.yml\",\"w\"))" &&
   chmod 644 /out/am.yml'
docker run --rm -v "$tmp":/w --entrypoint amtool "$AM" check-config /w/am.yml

step "compose ↔ K8S 告警名同步 + runbook 锚点"
python3 - <<'PY'
import glob, re, sys
bad = False
def parse(*paths):
    global bad
    groups, seen = {}, {}
    for path in paths:
        cur = None
        for line in open(path, encoding="utf-8"):
            if m := re.match(r"^  - name: (\S+)", line):
                if m.group(1) in groups:
                    print(f"FAIL group {m.group(1)} 重复（{path}）"); bad = True
                cur = groups.setdefault(m.group(1), [])
            elif (m := re.match(r"^      - alert: (\S+)", line)) and cur is not None:
                if m.group(1) in seen:
                    print(f"FAIL alert {m.group(1)} 同时出现在 {seen[m.group(1)]} 与 {path}"); bad = True
                seen[m.group(1)] = path
                cur.append(m.group(1))
    return groups
K8S_FILES = ["deploy/k8s/monitoring/alerts.yml", *sorted(glob.glob("services/*/deploy/alerts.k8s.yml"))]
COMP_FILES = ["deploy/compose/prometheus/alerts.yml", *sorted(glob.glob("services/*/deploy/alerts.compose.yml"))]
k8s = parse(*K8S_FILES)
comp = parse(*COMP_FILES)
for g, names in comp.items():
    if g not in k8s:
        print(f"FAIL group {g} 只在 compose 中"); bad = True; continue
    if set(names) != set(k8s[g]):
        print(f"FAIL group {g}: 仅 compose {sorted(set(names)-set(k8s[g]))}  仅 K8S {sorted(set(k8s[g])-set(names))}"); bad = True
only = sorted(set(k8s) - set(comp))
print(f"shared groups: {sorted(comp)}  K8S-only groups: {only}")
doc = open("docs/runbooks/alerts.md", encoding="utf-8").read()
anchors = set(re.findall(r'(?m)^#{2,4} (\S+)', doc))
for path in K8S_FILES + COMP_FILES:
    for a in re.findall(r"runbook: docs/runbooks/alerts\.md#(\S+)", open(path, encoding="utf-8").read()):
        if a not in {x.lower() for x in anchors}:
            print(f"FAIL {path}: runbook 锚点 #{a} 在 docs/runbooks/alerts.md 中不存在"); bad = True
total = sum(len(v) for v in k8s.values())
print(f"K8S alerts: {total}  compose alerts: {sum(len(v) for v in comp.values())}")
sys.exit(1 if bad else 0)
PY
echo; echo "ALERTS CHECK OK"
