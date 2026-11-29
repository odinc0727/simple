#!/usr/bin/env python3
"""仓库链接检查：Markdown 相对链接 / 锚点 + 全部受版本控制文本文件中的外部 URL。

用法：
  python3 scripts/check-links.py            # 相对链接 + 外部 URL（需要外网）
  python3 scripts/check-links.py --offline  # 只查相对链接与锚点（CI lint 阶段用，不依赖外网）

规则：
  * Markdown 中 [text](path#anchor)：文件 / 目录必须存在；指向 .md 的锚点必须匹配某个标题
    （GitHub 风格 slug：小写、去标点、空格变 -，中文保留）。
  * 外部 URL：先 HEAD，失败再 GET；2xx/3xx 视为有效；404/410/5xx 判为失效；
    网络错误（超时、TLS 重置，常见于本机网络无法访问的站点）与 401/403/429 只告警（WARN），不判失败。
  * 跳过：本地地址（localhost、127.0.0.1、*.svc、内部服务名）、示例占位符、模板变量、
    需要登录或强反爬的站点（见 SKIP_HOSTS），这些在报告中计入 skipped，不算失败。
  * 只用标准库，便于在任何 python:3.x 容器中运行。

参考：
  urllib.request https://docs.python.org/3/library/urllib.request.html
  GitHub 标题锚点规则 https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#section-links
"""

from __future__ import annotations

import argparse
import concurrent.futures
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# 需要登录 / 账号的页面，或对脚本请求固定返回 403/429 的站点：不判定，只计数
SKIP_HOSTS = {
        "github.com/settings",
        "app.slack.com",
        "console.cloud.google.com",
        "portal.azure.com",
        "hub.docker.com",
        "www.npmjs.com",
        "npmjs.com",
        "stackoverflow.com",
        "www.linkedin.com",
        "medium.com",
        "x.com",
        "twitter.com",
        "en.cppreference.com",  # Cloudflare 反爬，对脚本固定 403（浏览器可正常打开）
}
# 本地 / 集群内地址：compose 服务名（无点）、K8S “服务.命名空间”、文档保留网段 192.0.2.0/24（RFC 5737，演示中用作黑洞地址）
K8S_NAMESPACES = r"(simple|gateway|observability|monitoring|kafka|istio-system|kube-system)"
LOCAL_HOST_RE = re.compile(
        r"^(localhost|127\.|0\.0\.0\.0|\[::1\]|192\.0\.2\.|10\.|host\.docker\.internal|.*\.svc(\.cluster\.local)?$|"
        r".*\.(local|internal|example|test|invalid)$|example\.(com|org)$|[a-z0-9-]+$|[a-z0-9-]+\."
        + K8S_NAMESPACES
        + r"$)"
)
# URL 在第一个非 ASCII 字符处结束：中文注释里 URL 后常紧跟全角标点（如“）”“。”）
URL_RE = re.compile(r"https?://[\x21-\x7e]+")
URL_STOP = re.compile(r"[<>\"'`)\]}|,;\\]")
MD_LINK_RE = re.compile(r"(?<!!)\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
SKIP_SUFFIX = {".png", ".jpg", ".ico", ".svg", ".woff", ".woff2", ".tgz", ".dump", ".pb.go"}


def tracked_files() -> list[Path]:
        out = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
        files = []
        for name in out.splitlines():
                if (
                        any(name.endswith(s) for s in SKIP_SUFFIX)
                        or "/gen/" in f"/{name}"
                        or name.endswith(("lock.json", ".sum"))
                ):
                        continue
                files.append(ROOT / name)
        return files


def slug(title: str) -> str:
        t = re.sub(r"`|\*\*|__", "", title.strip()).lower()
        t = re.sub(r"[^\w\- \u4e00-\u9fff]", "", t)  # \w 已含中日韩文字；去掉其余标点
        return t.replace(" ", "-")


def anchors(md: Path) -> set[str]:
        seen: dict[str, int] = {}
        result = set()
        in_code = False
        for line in md.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("```"):
                        in_code = not in_code
                if in_code:
                        continue
                m = re.match(r"^#{1,6}\s+(.*?)\s*#*\s*$", line)
                if m:
                        s = slug(m.group(1))
                        n = seen.get(s, 0)
                        result.add(s if n == 0 else f"{s}-{n}")
                        seen[s] = n + 1
        return result


def check_relative(files: list[Path]) -> list[str]:
        errors = []
        for f in files:
                if f.suffix != ".md":
                        continue
                text = re.sub(r"```.*?```", "", f.read_text(encoding="utf-8"), flags=re.DOTALL)
                for target in MD_LINK_RE.findall(text):
                        if re.match(r"^[a-z]+:", target) or target.startswith("//"):
                                continue
                        path, _, frag = target.partition("#")
                        dest = f if not path else (f.parent / urllib.parse.unquote(path)).resolve()
                        rel = f.relative_to(ROOT)
                        if not dest.exists():
                                errors.append(f"{rel}: 链接目标不存在 {target}")
                        elif frag and dest.suffix == ".md" and urllib.parse.unquote(frag).lower() not in anchors(dest):
                                errors.append(f"{rel}: 锚点不存在 {target}")
        return errors


def collect_urls(files: list[Path]) -> dict[str, list[str]]:
        urls: dict[str, list[str]] = {}
        for f in files:
                try:
                        text = f.read_text(encoding="utf-8")
                except (UnicodeDecodeError, FileNotFoundError):
                        continue
                for u in URL_RE.findall(text):
                        u = URL_STOP.split(u, 1)[0].rstrip(".:'*")
                        if "{" in u or "$" in u or "<" in u or "%s" in u:
                                continue  # 模板变量 / 占位符
                        urls.setdefault(u, []).append(str(f.relative_to(ROOT)))
        return urls


def skip_reason(url: str) -> str | None:
        p = urllib.parse.urlsplit(url)
        host = (p.hostname or "").lower()
        if not host or LOCAL_HOST_RE.match(host):
                return "local"
        if host in SKIP_HOSTS or any((host + p.path).startswith(s) for s in SKIP_HOSTS):
                return "login/anti-bot"
        return None


def probe(url: str) -> tuple[str, str | None, bool]:
        """返回 (url, 错误, 是否确定失效)。确定失效：HTTP 404 / 410 / 5xx 等；
        网络错误（超时、TLS 被重置）与 401 / 403 / 429 视为“无法确认”，只告警不判失败。"""
        headers = {"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) simple-link-check/1.0", "Accept": "*/*"}
        target = url.split("#", 1)[0]
        last, code = None, 0
        for method in ("HEAD", "GET"):
                try:
                        req = urllib.request.Request(target, method=method, headers=headers)
                        with urllib.request.urlopen(req, timeout=20) as resp:
                                if resp.status < 400:
                                        return url, None, False
                                last, code = f"HTTP {resp.status}", resp.status
                except urllib.error.HTTPError as e:
                        last, code = f"HTTP {e.code}", e.code
                        e.close()
                        if e.code in (404, 410):
                                break
                except Exception as e:  # noqa: BLE001 —— 网络错误种类很多，统一记录
                        last, code = type(e).__name__ + ": " + str(e)[:80], 0
        return url, last, code >= 400 and code not in (401, 403, 429)


def main() -> int:
        ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
        ap.add_argument("--offline", action="store_true", help="只检查相对链接与锚点")
        args = ap.parse_args()
        files = tracked_files()
        errors = check_relative(files)
        print(f"relative links: {len(errors)} broken")
        if not args.offline:
                urls = collect_urls(files)
                todo = {u: w for u, w in urls.items() if not skip_reason(u)}
                print(
                        f"external urls: {len(urls)} found, {len(todo)} checked, {len(urls) - len(todo)} skipped (local / login)"
                )
                with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
                        for url, err, broken in pool.map(probe, sorted(todo)):
                                where = ", ".join(sorted(set(todo[url]))[:3])
                                if broken:
                                        errors.append(f"{err}  {url}  ← {where}")
                                elif err:
                                        print(f"WARN 无法确认（网络 / 反爬） {err}  {url}  ← {where}")
        for e in errors:
                print("BROKEN", e)
        print("LINKS OK" if not errors else f"LINKS FAIL ({len(errors)})")
        return 1 if errors else 0


if __name__ == "__main__":
        sys.exit(main())
