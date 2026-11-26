#!/usr/bin/env bash
# =============================================================================
# 线程转储 / 调用栈快照：scripts/threaddump.sh <service> [out_dir]
# =============================================================================
# 一律在容器内部执行，不需要宿主机安装 gdb / go / py-spy。输出保存到 diagnostics/out/。
#
#   Go（order、inventory）：
#     pprof goroutine dump（debug=2 为完整栈，等价于 Java jstack）
#     https://pkg.go.dev/runtime/pprof#Profile ；https://go.dev/doc/diagnostics
#   C++ bRPC（pricing、promotion、risk、recommendation）：
#     1) bRPC 内置 /threads（pthread 栈）与 /bthreads/all（所有存活 bthread 的状态）
#        https://github.com/apache/brpc/blob/master/docs/cn/builtin_service.md （内置服务一览，含 /threads、/bthreads）
#     2) eu-stack -p 1：elfutils 抓取所有线程原生栈（需要容器 cap_add: SYS_PTRACE）
#        https://sourceware.org/elfutils/
#   Python（notification）：py-spy dump --pid 1 + python -m asyncio pstree 1（协程任务树，Python 3.14+）
#        https://github.com/benfred/py-spy ；https://docs.python.org/3/library/asyncio-tools.html
#   C（payment-adapter）：eu-stack -p 1，失败时 gdb -batch -ex "thread apply all bt"
#   Node.js（bff）：诊断报告 Diagnostic Report —— 进程以 --report-on-signal 启动，发 SIGUSR2 后在 /tmp 生成
#        report.*.json（JS 栈、原生栈、libuv 句柄、堆统计）。https://nodejs.org/api/report.html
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
  pricing|promotion|risk|recommendation)
    case "$svc" in pricing) port=8001 ;; promotion) port=8002 ;; risk) port=8003 ;; recommendation) port=8004 ;; esac
    f="$out/$svc-threads-$ts.txt"
    {
      echo "===== eu-stack -p 1 ====="
      "${C[@]}" exec -T "$svc" eu-stack -p 1 2>&1 || echo "(eu-stack failed: is cap_add SYS_PTRACE set?)"
      echo; echo "===== bRPC /bthreads/all（所有存活 bthread；/bthreads 本身只显示用法） ====="
      "${C[@]}" exec -T "$svc" curl -fsS "http://localhost:$port/bthreads/all" 2>&1 || true
    } > "$f"
    echo "thread dump: $f ($(grep -c '^TID ' "$f" || true) threads)"
    ;;
  payment-adapter)
    # C 服务：eu-stack（elfutils）抓全部线程栈；gdb 作为备选
    # https://sourceware.org/elfutils/  https://sourceware.org/gdb/current/onlinedocs/gdb.html/Threads.html
    f="$out/$svc-threads-$ts.txt"
    "${C[@]}" exec -T "$svc" eu-stack -p 1 > "$f" 2>&1 \
      || "${C[@]}" exec -T "$svc" gdb -p 1 -batch -ex 'thread apply all bt' > "$f" 2>&1
    echo "thread dump: $f ($(grep -c '^TID ' "$f" || true) threads)"
    ;;
  bff)
    f="$out/$svc-report-$ts.json"
    name=$("${C[@]}" exec -T bff sh -c 'kill -USR2 1; sleep 1; ls -t /tmp/report.*.json | head -1')
    "${C[@]}" exec -T bff cat "$name" > "$f"
    python3 - "$f" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
h = r["header"]
print(f"node diagnostic report: {sys.argv[1]}")
print(f"  event={h['event']} node={h['nodejsVersion']} pid={h['processId']}")
print(f"  js stack: {r['javascriptStack']['message']}")
print(f"  native frames: {len(r['nativeStack'])}  libuv handles: {len(r['libuv'])}  "
      f"heap used: {r['javascriptHeap']['usedMemory'] // 1048576} MiB")
PY
    ;;
  notification)
    f="$out/$svc-pyspy-$ts.txt"
    {
      echo "===== py-spy dump --pid 1（OS 线程 / Python 帧） ====="
      "${C[@]}" exec -T "$svc" py-spy dump --pid 1
      # asyncio 服务的主线程通常只停在 epoll_wait，真正"卡在哪"要看协程任务树：
      # Python 3.14+ 的 python -m asyncio pstree <pid> 远程读取任务 await 链（需 SYS_PTRACE）
      # https://docs.python.org/3/library/asyncio-tools.html
      echo; echo "===== python -m asyncio pstree 1（协程 await 链） ====="
      "${C[@]}" exec -T "$svc" python -m asyncio pstree 1
    } > "$f" 2>&1
    echo "py-spy + asyncio pstree: $f ($(grep -c '(T)' "$f") asyncio tasks)"
    ;;
  *)
    echo "unknown service: $svc" >&2; exit 2 ;;
esac
