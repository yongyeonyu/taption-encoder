# 贡献指南

本文件只管**提交流程**。构建、测试、模拟器和推送钩子见 [`README.md`](README.md#build-and-test)；
审查标准见 [`docs/code-review/README.md`](docs/code-review/README.md)；AI 会话的工作规则见 [`CLAUDE.md`](CLAUDE.md)。

## 开工前

1. 读 [`docs/code-review/README.md`](docs/code-review/README.md)——标准、风险分级、流程都在那里。
2. 按风险级别判断这次改动要几道闸（T1 核心 / T2 功能 / T3 低风险）。
3. 启用推送前验证（每个 clone 一次）：`git config core.hooksPath .githooks`。

## 硬规则

- **直接在 `main` 上工作**（维护者 2026-11-16 决定）：不开 worktree、不开功能分支、不走 PR。
  在主 checkout 的 `main` 上提交，经推送前验证后直接推 `origin/main`。
- **验证必须绿。** 构建通过、全部测试通过、无新增警告；绝不 `SKIP_VERIFY`。
- **提交要小而专一**，一个提交一件事，便于回滚。
- **T1 发布前必须有真机验证记录**（设备 / iOS 版本 / 结果），写进提交说明或发布记录。

## 提交

- 提交：`feat:` / `fix:` / `refactor:` / `perf:` / `build:` / `docs:` / `chore:` 前缀，可带作用域，如 `fix(a11y):`。
- 新增 Swift 文件（含测试文件）必须**手工注册**到 `project.pbxproj`——本工程不用同步文件夹，
  漏注册的测试会静默不执行。

## 推送

30 秒内不要连推两次：CI 的 `cancel-in-progress` 加共享工作目录会让前一次构建中途被杀。

## 审查

单人维护，所以"审查"= 隔夜复审自己的 diff：T1 / T2 改动推送后至少隔一天再按
[`docs/code-review/checklist.md`](docs/code-review/checklist.md) 走一遍，发现问题直接在 `main` 上修。
配合 AI 复审补漏。T1 / T2 改动发布前必须做完这一步。
