#!/usr/bin/env bash
# =============================================================================
# 线程转储 / 调用栈快照：scripts/threaddump.sh <service> [out_dir]
# =============================================================================
# 一律在容器内部执行，不需要宿主机安装 gdb / go / py-spy。输出保存到 diagnostics/out/。
#
#   Go（order、inventory）：
#     pprof goroutine dump（debug=2 为完整栈，等价于 Java jstack）
#     https://pkg.go.dev/runtime/pprof#Profile ；https://go.dev/doc/diagnostics
#   C++ bRPC（pricing、promotion）：
#     1) bRPC 内置 /threads（pthread 栈）与 /bthreads（bthread 状态）
#        https://github.com/apache/brpc/blob/master/docs/cn/threads.md
#     2) eu-stack -p 1：elfutils 抓取所有线程原生栈（需要容器 cap_add: SYS_PTRACE）
#        https://sourceware.org/elfutils/
#   Python（notification，规划中）：py-spy dump --pid 1
#        https://github.com/benfred/py-spy
#   C（payment-adapter，规划中）：eu-stack / gdb -batch -ex "thread apply all bt"
# =============================================================================
set -euo pipefail
svc="${1:?usage: threaddump.sh <service> [out_dir]}"
out="${2:-$(cd "$(dirname "$0")/.." && pwd)/diagnostics/out}"
mkdir -p "$out"
ts="$(date +%Y%m%d-%H%M%S)"
C=(docker compose -f "$(cd "$(dirname "$0")/.." && pwd)/deploy/compose/compose.yaml")

case "$svc" in
  order|inventory)
    f="$out/$svc-goroutines-$ts.txt"
    "${C[@]}" exec -T "$svc" curl -fsS "http://localhost:8080/debug/pprof/goroutine?debug=2" > "$f"
    echo "goroutine dump: $f ($(grep -c '^goroutine ' "$f") goroutines)"
    ;;
  pricing|promotion)
    port=$([[ "$svc" == pricing ]] && echo 8001 || echo 8002)
    f="$out/$svc-threads-$ts.txt"
    {
      echo "===== eu-stack -p 1 ====="
      "${C[@]}" exec -T "$svc" eu-stack -p 1 2>&1 || echo "(eu-stack failed: is cap_add SYS_PTRACE set?)"
      echo; echo "===== bRPC /bthreads ====="
      "${C[@]}" exec -T "$svc" curl -fsS "http://localhost:$port/bthreads" 2>&1 || true
    } > "$f"
    echo "thread dump: $f ($(grep -c '^TID ' "$f" || true) threads)"
    ;;
  notification)
    f="$out/$svc-pyspy-$ts.txt"
    "${C[@]}" exec -T "$svc" py-spy dump --pid 1 > "$f"
    echo "py-spy dump: $f"
    ;;
  *)
    echo "unknown service: $svc" >&2; exit 2 ;;
esac
