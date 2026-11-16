# 贡献指南

本文件只管**分支与 PR 流程**。构建、测试、模拟器和推送钩子见 [`README.md`](README.md#build-and-test)；
审查标准见 [`docs/code-review/README.md`](docs/code-review/README.md)；AI 会话的工作规则见 [`CLAUDE.md`](CLAUDE.md)。

## 开工前

1. 读 [`docs/code-review/README.md`](docs/code-review/README.md)——标准、风险分级、流程都在那里。
2. 按风险级别判断这次改动要几道闸（T1 核心 / T2 功能 / T3 低风险）。
3. 启用推送前验证（每个 clone 一次）：`git config core.hooksPath .githooks`。

## 硬规则

- **不直接推 `main`。** 一切改动走分支 + PR。（已由分支保护强制，管理员也不例外——见
  [docs/code-review §6](docs/code-review/README.md)）
- **PR ≤ 400 行。** 超了就拆；拆不动的，在描述里说明为什么。
- **CI 必须绿。** 构建通过、全部测试通过（1.1.15 时约 496 个）、无新增警告。
- **T1 / T2 开 PR 后至少等 24 小时再合并**（维护者 2026-11-16 确认保留）。冷却**按 PR 分别计算**：
  以每个 PR 自己的 `createdAt` 为准，不能看第一个 PR 的时间就合并一整串。T3 不需要冷却。
- **T1 还必须附真机验证记录**（设备 / iOS 版本 / 结果）。

## 分支与提交

- 分支：`feat/`、`fix/`、`refactor/`、`perf/`、`docs/`、`chore/`；AI 产出可用 `codex/` 前缀，便于识别。
- 提交：`feat:` / `fix:` / `refactor:` / `perf:` / `build:` / `docs:` / `chore:` 前缀，可带作用域，如 `fix(a11y):`。
- 合并：一律 **squash**，`main` 上一条提交对应一个 PR。
- 新增 Swift 文件（含测试文件）必须**手工注册**到 `project.pbxproj`——本工程不用同步文件夹，
  漏注册的测试会静默不执行。

## 堆叠 PR

一个功能超过 400 行时拆成一串：

1. 每个 PR 的 base 设为**上一个 PR 的分支**，第一个的 base 是 `main`。
2. CI 只对 base 为 `main` 的 PR 自动触发，其余手动触发：`gh workflow run ci.yml --ref <branch>`。
3. **自下而上合并**：先合最底下的。合并后把下一个 rebase 到 `main`，再 `gh pr edit <n> --base main`；
   base 还指向旧分支时 GitHub 会显示 `CONFLICTING/DIRTY`，这不是代码问题。
4. 每个 PR 各自满足冷却和验证条件。

## 开 PR

模板会自动带出（`.github/pull_request_template.md`）。填完风险级别与验证项。
同一个分支 30 秒内不要连推两次：CI 的 `cancel-in-progress` 加共享工作目录会让前一次构建中途被杀。

## 审查

单人维护，所以"审查"= 隔夜复审自己的 diff：PR 开好后至少隔一天再读，按
[`docs/code-review/checklist.md`](docs/code-review/checklist.md) 走一遍，把发现写成评论再改。
配合 AI 复审补漏。这条不是可选项，是 T1 / T2 的合并条件。
