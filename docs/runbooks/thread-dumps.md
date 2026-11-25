# 线程转储（Thread Dump）

> 目标：服务"卡住 / 变慢 / CPU 飙高"时，在**不重启**的前提下拿到每个线程（及 goroutine / bthread / 协程）的调用栈。
> 所有工具都在容器内运行，宿主机不需要安装 gdb / go / py-spy。

## 速查

| 服务 | 语言 | compose | K8S |
| --- | --- | --- | --- |
| order、inventory | Go | `scripts/threaddump.sh order` | `kubectl exec deploy/order -c order -- curl -s 'localhost:8080/debug/pprof/goroutine?debug=2'` |
| pricing、promotion、risk、recommendation | C++ bRPC | `scripts/threaddump.sh pricing` | `kubectl exec … -c pricing -- eu-stack -p 1`；`curl localhost:8001/bthreads/all` |
| payment-adapter | C | `scripts/threaddump.sh payment-adapter` | `kubectl debug --profile=sysadmin` 临时容器 + gdb（见下） |
| notification | Python 3.15 asyncio | `scripts/threaddump.sh notification` | `kubectl debug` 临时容器 + `py-spy dump` |
| bff | Node.js 26 | `scripts/threaddump.sh bff` | `kubectl exec deploy/bff -c bff -- kill -USR2 1` → `/tmp/report.*.json` |

输出保存在 `diagnostics/out/`（已 git ignore）。

## compose（实测）

compose 中 C/C++/Python 容器已 `cap_add: SYS_PTRACE`（见 compose.yaml），因此可直接 `exec` 抓栈。

```console
$ sudo bash scripts/threaddump.sh order
goroutine dump: diagnostics/out/order-goroutines-….txt (33 goroutines)

$ sudo bash scripts/threaddump.sh pricing          # eu-stack（13 个 pthread，带符号）+ /threads + /bthreads/all（5 个 bthread）
#   可见 bthread::TaskGroup::run_main_task、brpc::Server::RunUntilAskedToQuit 等

$ sudo bash scripts/threaddump.sh payment-adapter  # 7 个线程：main(sigwait)、relay_main、exporter_main、4×MHD-worker

$ sudo bash scripts/threaddump.sh notification
py-spy + asyncio pstree: diagnostics/out/notification-pyspy-20261126-025640.txt (13 asyncio tasks)

$ sudo bash scripts/threaddump.sh bff
node diagnostic report: diagnostics/out/bff-report-20261126-023729.json
event=SIGUSR2 node=v26.13.1 pid=1
native frames: 4  libuv handles: 18  heap used: 33 MiB
```

### Python asyncio：为什么还要 `asyncio pstree`

asyncio 服务的 OS 主线程几乎总是停在 `epoll_wait`，`py-spy dump` 看不出"哪个协程卡在哪"。
Python 3.14+ 提供 `python -m asyncio pstree <pid>`（https://docs.python.org/3/library/asyncio-tools.html），
远程读取每个 Task 的 await 链。**真实案例**（本仓库 M7 演练中发现）：RabbitMQ 重启后 notification 不再消费，
`pstree` 直接指出卡点：

```text
└── (T) Task-3
    └──  consume /app/notification/main.py:223
        └──  consume_once /app/notification/main.py:236
            └──  connect …/aio_pika/connection.py:491
                …
                └── (T) Task-134
                    └──  Connection.connect …/aiormq/connection.py:568
                        └──  FrameReceiver.get_frame …/aiormq/connection.py:178
                            └──  StreamReader.readexactly …/asyncio/streams.py:777
```

即：TCP 已连上（broker 启动早期），但 AMQP 握手帧永远没到，且没有超时。修复见 commit `fix(notification)`（连接超时 + 显式重连循环）。

### Node.js 诊断报告

BFF 以 `node --report-on-signal --report-signal=SIGUSR2 --report-directory=/tmp` 启动（Dockerfile CMD）。
报告包含 JS 栈、原生栈、libuv 句柄、堆统计、环境信息（https://nodejs.org/api/report.html）。
事件循环空闲时 JS 栈为空属正常；CPU 打满时 JS 栈即热点位置。

## K8S（实测，kind）

应用镜像是精简运行时，**不应**为了排障在镜像中常驻调试工具或给业务容器加 `SYS_PTRACE`。
做法：`kubectl debug` 注入**临时容器**（ephemeral container），`--target` 共享目标容器的 PID 命名空间，
`--profile=sysadmin` 授予 ptrace 能力（https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/#ephemeral-container）。
临时容器无法删除，运行 `sleep N` 让它到时自行退出。

### Go：pprof（无需临时容器）

```console
$ kubectl -n simple exec deploy/order -c order -- curl -s 'localhost:8080/debug/pprof/goroutine?debug=2' > order-goroutines.txt
$ grep -c '^goroutine ' order-goroutines.txt
49
```

### C++ bRPC：eu-stack 与 /bthreads/all（镜像自带 elfutils）

```console
$ kubectl -n simple exec deploy/pricing -c pricing -- eu-stack -p 1 | grep -c '^TID'
13
$ kubectl -n simple exec deploy/pricing -c pricing -- curl -s localhost:8001/bthreads/all   # 5 个 bthread
```

> 注意：`/bthreads` 只显示用法说明，要用 `/bthreads/all`（或 `/bthreads/<id>`）。

### C payment-adapter：临时容器 + gdb

```console
$ P=$(kubectl -n simple get pod -l app=payment-adapter -o name | head -1)
# 借用带 gdb 的镜像（simple/pricing:dev 含 gdb + elfutils），IfNotPresent 避免去仓库拉
$ kubectl -n simple debug $P --image=simple/pricing:dev --image-pull-policy=IfNotPresent \
    --target=payment-adapter --profile=sysadmin -c dbg-gdb2 -- sleep 300
$ kubectl -n simple exec $P -c dbg-gdb2 -- gdb /proc/1/root/usr/local/bin/payment-adapter -p 1 -batch \
    -ex 'set sysroot /proc/1/root' -ex 'thread apply all bt'
Thread 7 (Thread 0x7f38289ed6c0 (LWP 11) "payment-adapter"):
#4  0x00000000004049cb in exporter_main (arg=<optimized out>) at src/otel.c:191
Thread 6 (Thread 0x7f38281ec6c0 (LWP 12) "payment-adapter"):
#8  0x00000000004041a0 in idle_wait (conn=0x7f381c04b450, ms=<optimized out>) at src/relay.c:127
#9  relay_main (arg=<optimized out>) at src/relay.c:237
Thread 5..2 "MHD-worker"
Thread 1 (Thread 0x7f3828d0ff40 (LWP 1) "payment-adapter"):
#4  0x00007f3829a9d05c in sigwait () from /proc/1/root/lib/x86_64-linux-gnu/libc.so.6
#5  0x00000000004027d4 in main () at src/main.c:360
```

踩坑（均已实测）：

- 只写 `gdb -p 1` 或用 `/proc/1/exe`：报 `Input/output error`，必须给出 `/proc/1/root/...` 下的可执行文件路径；
- 不加 `set sysroot /proc/1/root`：gdb 会去临时容器自己的文件系统找 libc 等共享库，栈无法解析；
- `eu-stack` 在临时容器里无法展开目标进程的栈（找不到目标的 ELF），改用上面的 gdb。

### Python：临时容器 + py-spy

```console
$ P=$(kubectl -n simple get pod -l app=notification -o name | head -1)
$ kubectl -n simple debug $P --image=simple/notification:dev --image-pull-policy=IfNotPresent \
    --target=notification --profile=sysadmin -c dbg-pyspy -- sleep 600
$ kubectl -n simple exec $P -c dbg-pyspy -- py-spy dump --pid 1
Process 1: python -m notification.main
Thread 1 (idle): "MainThread"  …
```

### Node.js：诊断报告

```console
$ kubectl -n simple exec deploy/bff -c bff -- sh -c 'kill -USR2 1; sleep 1; ls -t /tmp/report.*.json | head -1'
/tmp/report.20261125.183735.1.0.001.json          # 22506 字节
$ kubectl -n simple cp -c bff <pod>:/tmp/report.20261125.183735.1.0.001.json ./bff-report.json
```
