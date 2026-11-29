# 代码格式

所有规则文件都在仓库根目录，格式化与检查只依赖 docker：

```bash
scripts/format.sh            # 就地格式化（C/C++、Python、Go）
scripts/format.sh --check    # 只检查；scripts/ci/lint.sh 调用，各服务 services/<name>/ci.sh lint 只检查本服务
```

| 语言 | 工具（固定版本） | 规则 | 缩进 |
|---|---|---|---|
| C / C++ | clang-format 23.1.5（[PyPI 官方打包](https://pypi.org/project/clang-format/)，在 `python:3.15.2-slim-trixie` 容器里安装） | [`.clang-format`](../.clang-format)：Google 风格为基础，行宽 120，`IndentWidth` / `ContinuationIndentWidth` 8，`AccessModifierOffset: -8`，连续赋值对齐，指针靠左（`int* p`），大括号不换行 | 8 个空格 |
| Python | ruff format 0.17.6（镜像 `ghcr.io/astral-sh/ruff:0.17.6`） | [`ruff.toml`](../ruff.toml)：`indent-width = 8`、`line-length = 120`，双引号 | 8 个空格 |
| Go | gofmt（Go 1.27.4） | 不可配置 | tab（编辑器按 8 列显示） |

`.clang-format` 与用户 competition 项目使用的配置完全一致。选项说明：https://clang.llvm.org/docs/ClangFormatStyleOptions.html

## 为什么 Go 不改成 8 个空格

gofmt 是 Go 的官方格式，规定**用 tab 缩进、用空格对齐**，没有任何选项能改成空格缩进；
Go 社区工具（`go vet`、`gopls`、代码审查）都默认代码已经过 gofmt，`gofmt -l` 有输出就视为不合格。
见 Effective Go 的 Formatting 一节：https://go.dev/doc/effective_go#formatting

所以 Go 代码保持 gofmt 输出不变，只在 [`.editorconfig`](../.editorconfig) 里设置 `[*.go] indent_style = tab`、`tab_width = 8`、
`indent_size = 8`，让编辑器、GitHub（读取 .editorconfig 决定 tab 显示宽度）把 tab 显示成 8 列，视觉上与 C/C++/Python 的
8 空格一致。EditorConfig 文档：https://editorconfig.org/

## 与 lint 规则的关系

- ruff 的 `E111` / `E114` / `E117`（缩进必须是 4 的倍数 / 过度缩进）、`W191`（tab 缩进）、`E501`（行宽）与格式化器的职责重叠，
  在 `ruff.toml` 里显式关闭（https://docs.astral.sh/ruff/formatter/#conflicting-lint-rules）。
- `ruff.toml` 的 `target-version = "py312"`：`scripts/`、`e2e/` 下的脚本由宿主机 `python3` 直接运行（GitHub ubuntu-24.04
  runner 为 3.12），格式化不能输出 3.14+ 才有的语法（PEP 758 不带括号的 `except A, B:`）；`ruff check` 在该目标版本下会把
  这类语法报为错误。只在 3.15 容器里运行的 `services/notification` 在自己的 `pyproject.toml` 里设 `py315`。
- clang-format 会按 Google 风格重排 `#include` 分组（系统头 → 第三方 → 本项目），并把超过 120 列的注释与字符串字面量拆行
  （相邻字符串字面量在编译期拼接，语义不变）。

## 格式化提交与 git blame

一次性的全仓格式化放在单独的提交里（只改格式），它的 hash 记录在 [`.git-blame-ignore-revs`](../.git-blame-ignore-revs)。
本地让 `git blame` 跳过它：

```bash
git config blame.ignoreRevsFile .git-blame-ignore-revs
```

GitHub 的 blame 页面会自动读取该文件：https://docs.github.com/en/repositories/working-with-files/using-files/viewing-and-understanding-files#ignore-commits-in-the-blame-view
