# Codex Hooks

极简的 Codex 异步任务派发与完成回调方案。

它参考了 `claude-code-hooks` 的目录模型和使用方式，但针对 Codex CLI 做了适配：

- 不依赖外部全局 hook 配置
- 基于 `codex exec --json` 收集线程和结果
- 在任务退出后直接调用完成通知脚本

## 工作流

```text
dispatch-codex.sh
  -> 创建 task directory
  -> 写 meta.json / state.json
  -> 启动 codex_run.py
  -> Codex exec 完成
  -> dispatch 调用 notify-agi.sh
  -> 写 result.json / wake.json
  -> 同步刷新 latest.json / pending-wake.json
```

## 目录结构

默认状态目录：

```text
$XDG_STATE_HOME/codex-hooks
or
$HOME/.local/state/codex-hooks
```

单个任务结构：

```text
tasks/<task-id>/
  meta.json
  state.json
  output.txt
  events.jsonl
  last-message.txt
  progress.json
  progress.md
  result.json
  pending-wake.json
```

根目录还会维护两份“最近任务”的快捷索引：

```text
latest-progress.json
latest-progress.md
```

仓库本身的目录结构如下：

```text
codex_hooks/
  README.md
  config.env.example
  hooks/
    notify-agi.sh
  scripts/
    dispatch-codex.sh
    run-codex.sh
    codex_run.py
  skills/
    codex-hooks/
      SKILL.md
```

各目录职责：

- `scripts/`: 核心执行逻辑。负责任务派发、调用 Codex CLI、解析 JSON 事件流、刷新进度文件。
- `hooks/`: 任务完成后的回调逻辑。负责任务结果归档、生成 wake 文件、可选向 OpenClaw 发送消息。
- `skills/`: 给 OpenClaw / Codex 使用的约定说明，告诉上层代理“什么时候该调用这个项目、该怎么拼 prompt、该读哪些状态文件”。
- `config.env.example`: 本机部署时可参考的环境变量模板。

## 文件说明

- [scripts/dispatch-codex.sh](/Users/joe/code/codex_hooks/scripts/dispatch-codex.sh): 任务入口。创建任务目录、写元数据、启动 Codex runner，并在结束后触发通知脚本。
- [scripts/codex_run.py](/Users/joe/code/codex_hooks/scripts/codex_run.py): Codex 运行器。基于 `codex exec --json` 采集事件、线程 id 和最后一条消息。
- `progress.json` / `progress.md`: 当前任务的最新 TODO、当前步骤、最近命令和最新一条 agent 消息，运行中会持续刷新。
- `latest-progress.json` / `latest-progress.md`: 最近一个任务的进度快照，方便 OpenClaw 直接轮询，不必先知道 task id。
- [hooks/notify-agi.sh](/Users/joe/code/codex_hooks/hooks/notify-agi.sh): 完成回调。生成结果文件和 wake 文件，可选调用 `openclaw message send`。
- [scripts/run-codex.sh](/Users/joe/code/codex_hooks/scripts/run-codex.sh): `codex_run.py` 的薄包装。
- [config.env.example](/Users/joe/code/codex_hooks/config.env.example): 示例环境变量配置。
- [skills/codex-hooks/SKILL.md](/Users/joe/code/codex_hooks/skills/codex-hooks/SKILL.md): 推荐给 OpenClaw / Codex 使用的执行规范，格式参考 `claude-code-hooks`，包含默认中文、派发命令、prompt 写法和 TODO 进度协议。

更细一点的职责拆分如下：

### `scripts/dispatch-codex.sh`

它是整个项目的主入口，主要负责：

- 解析命令行参数，例如 `--prompt`、`--workdir`、`--sandbox`、`--notify-channel`
- 生成 `task_id` 并创建 `tasks/<task-id>/` 目录
- 初始化 `meta.json`、`state.json`、`progress.json`
- 自动向用户 prompt 追加一段 progress protocol，要求 Codex 输出标准化 TODO
- 调用 `codex_run.py`
- 在 Codex 退出后，根据退出码把任务标记为 `done` 或 `failed`
- 调用 `hooks/notify-agi.sh` 做收尾

你可以把它理解为“调度器 + 生命周期管理器”。

### `scripts/codex_run.py`

它是实际和 `codex exec` 打交道的 runner，主要负责：

- 根据传入参数组装 `codex exec --json` 命令
- 启动 Codex 子进程，并持续读取 stdout
- 把原始输出写入 `events.jsonl`
- 从 JSON 事件中提取：
  - `thread_id`
  - 最后一条 `agent_message`
  - 最近一次 `command_execution`
- 解析 ` ```codex-progress ` 代码块，生成结构化 TODO 数据
- 刷新：
  - `tasks/<task-id>/progress.json`
  - `tasks/<task-id>/progress.md`
  - `latest-progress.json`
  - `latest-progress.md`
- 任务结束时，把仍处于 `in_progress` 的 TODO 自动收尾成 `completed`

你可以把它理解为“Codex 事件采集器 + 进度转换器”。

### `hooks/notify-agi.sh`

它是任务结束后的回调脚本，主要负责：

- 读取任务目录中的 `meta.json`、`thread-id.txt`、`last-message.txt`
- 生成标准化的 `result.json`
- 生成供外部系统消费的 `pending-wake.json`
- 刷新根目录的 `latest.json` 和 `pending-wake.json`
- 如果设置了 `notify_channel` 和 `notify_target`，则调用 `openclaw message send` 发送完成通知

你可以把它理解为“结果归档器 + 回调通知器”。

### `skills/codex-hooks/SKILL.md`

这不是运行时必须依赖的代码，但它非常重要，因为它定义了上层代理如何正确使用这个项目：

- 什么情况下应该把任务派发给 Codex
- 默认 prompt 应该怎么写
- 默认使用中文
- 查看中途进度时优先读哪些文件
- 什么时候等回调，什么时候主动查状态

如果这个项目是给 OpenClaw 配套用的，这份技能文档其实就是“接入协议说明”。

## 代码执行链路

从一次任务被派发，到任务完成，代码层面的执行顺序大致是：

1. 外部系统或人工调用 `scripts/dispatch-codex.sh`
2. `dispatch-codex.sh` 创建任务目录并初始化状态文件
3. `dispatch-codex.sh` 给 prompt 自动追加 progress protocol
4. `dispatch-codex.sh` 启动 `scripts/codex_run.py`
5. `codex_run.py` 运行 `codex exec --json`
6. Codex 输出 JSON 事件流和普通文本
7. `codex_run.py` 解析事件，提取 thread id、最后消息、最近命令、TODO 进度
8. `codex_run.py` 持续刷新 `progress.json` / `progress.md`
9. Codex 退出后，`dispatch-codex.sh` 更新任务状态
10. `dispatch-codex.sh` 调用 `hooks/notify-agi.sh`
11. `notify-agi.sh` 生成 `result.json`、`pending-wake.json`，并可选发送通知

也就是说：

- `dispatch-codex.sh` 负责“前后调度”
- `codex_run.py` 负责“中间执行和采集”
- `notify-agi.sh` 负责“结束收尾和通知”

## 单个任务目录详解

每次派发任务后，都会在状态根目录下生成：

```text
tasks/<task-id>/
```

里面的每个文件含义如下：

- `meta.json`: 任务静态元信息。包括 prompt、workdir、通知参数、模型参数、启动时间等。适合排查“这个任务当时是怎么派发出去的”。
- `state.json`: 任务动态状态。包括 `running` / `done` / `failed`、退出码、更新时间、thread id 等。适合做程序化状态判断。
- `output.txt`: 当前任务的控制台完整输出，适合人类阅读和排障。
- `events.jsonl`: 原始事件流归档。里面混有 `codex exec --json` 事件和终端输出，是最底层的追踪材料。
- `last-message.txt`: Codex 最后一条 agent 消息。如果你只关心最终回答，通常先看这个。
- `thread-id.txt`: 本次 Codex 线程 id，方便和外部系统做关联。
- `progress.json`: 从 `codex-progress` 代码块解析出的结构化进度，适合机器读取。
- `progress.md`: 面向人类阅读的进度快照，适合直接在界面里展示。
- `result.json`: 任务完成后的标准结果对象，供上层系统消费。
- `pending-wake.json`: 用于告诉外部系统“任务已完成、可以来取结果了”的唤醒信号。

## 根目录快捷文件详解

除了按任务分目录保存，这个项目还会维护几份“最近任务”快捷文件：

- `latest-task`: 最近一次任务的 `task_id`
- `latest.json`: 最近一次完成任务的结果摘要
- `pending-wake.json`: 最近一次完成任务的 wake 信号
- `latest-progress.json`: 最近一次任务的结构化进度
- `latest-progress.md`: 最近一次任务的可读进度

这样做的目的，是让外部系统不用先知道 `task_id`，也能直接读取“最近一个任务”的状态。

## 输入输出关系

这个项目没有 HTTP API，它的接口主要是“命令行参数 + 文件输出”。

输入：

- `dispatch-codex.sh` 的命令行参数
- 环境变量，例如 `CODEX_BIN`、`CODEX_HOOKS_RESULT_DIR`
- 上层系统传下来的通知上下文，例如 `notify_channel`、`notify_target`

输出：

- 任务目录下的一组 JSON / Markdown / 文本文件
- 可选的 OpenClaw 消息发送

因此它非常适合作为本地 worker、异步代理执行器、或上层编排系统的底层执行组件。

## 安装

确保脚本可执行：

```bash
chmod +x /path/to/repo/scripts/dispatch-codex.sh
chmod +x /path/to/repo/scripts/run-codex.sh
chmod +x /path/to/repo/hooks/notify-agi.sh
```

这些命令的作用是给 shell 脚本增加执行权限。加完后，系统才允许你直接运行这些文件。

推荐的部署前提：

- 已安装 `bash`
- 已安装 `python3`
- 已安装 `jq`
- 已安装并可直接运行 `codex`
- 如果要用完成通知，已安装并可直接运行 `openclaw`

可以这样快速检查：

```bash
command -v bash
command -v python3
command -v jq
command -v codex
command -v openclaw
```

## 使用

基础任务：

```bash
/path/to/repo/scripts/dispatch-codex.sh \
  -p "实现一个 Python 爬虫" \
  -n "my-scraper" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --workdir /path/to/project
```

发送完成通知到指定渠道：

```bash
/path/to/repo/scripts/dispatch-codex.sh \
  -p "修复这个项目里的测试失败" \
  -n "fix-tests" \
  --notify-channel feishu \
  --notify-target oc_xxx_chat_id \
  --workdir /path/to/project
```

附加参数在 `--` 后透传给 `codex exec`：

```bash
/path/to/repo/scripts/dispatch-codex.sh \
  -p "Analyze this repo" \
  --workdir /path/to/project \
  -- --search
```

## 环境变量

- `CODEX_HOOKS_RESULT_DIR`: 任务状态根目录
- `CODEX_HOOKS_RUNNER`: 自定义 runner 路径
- `CODEX_BIN`: Codex 可执行文件路径
- `OPENCLAW_BIN`: OpenClaw CLI 路径
- `OPENCLAW_NOTIFY_CHANNEL`: 默认通知渠道，例如 `telegram`、`feishu`
- `OPENCLAW_NOTIFY_TARGET`: 默认通知目标，例如 chat id
- `OPENCLAW_NOTIFY_REPLY_TO`: 默认 reply-to message id
- `OPENCLAW_NOTIFY_THREAD_ID`: 默认 thread id

## 会话回传

如果你希望“任务在哪个会话里发起，就回到哪个会话里”，在派发任务时把当前会话上下文一并传给脚本：

- `--notify-channel`
- `--notify-target`
- `--reply-to`
- `--thread-id`

或者由上层系统在调用脚本前导出这些环境变量：

- `OPENCLAW_NOTIFY_CHANNEL`
- `OPENCLAW_NOTIFY_TARGET`
- `OPENCLAW_NOTIFY_REPLY_TO`
- `OPENCLAW_NOTIFY_THREAD_ID`

## 设计取舍

- 用“每任务单目录”替代全局状态文件，避免并发覆盖
- 不依赖 Codex 的外部 hook 机制，任务结束后直接执行通知
- runner 保持单一职责：调用 `codex exec`、落盘 JSONL 事件、提取 thread id 和最后结果
- 派发脚本会自动追加一段 progress protocol，要求 Codex 在首个命令前输出 TODO 列表，并在计划变化或步骤切换时重新输出
- runner 会解析 ` ```codex-progress ` 代码块并持续刷新：
  - `tasks/<task-id>/progress.json`
  - `tasks/<task-id>/progress.md`
  - `${CODEX_HOOKS_RESULT_DIR}/latest-progress.json`
  - `${CODEX_HOOKS_RESULT_DIR}/latest-progress.md`
- 任务结束时，runner 会把仍处于 `in_progress` 的 TODO 自动收尾为 `completed`，避免最终进度文件停在未闭合状态

## Progress 协议

派发脚本会把下面这类要求自动附加到 prompt 中，因此调用方通常不需要自己拼接：

```text
- 在执行第一个命令前先输出一份 TODO 列表
- TODO 至少要有 1 项，哪怕任务非常简单
- 当前步骤变化、计划变化、步骤完成时，重新输出完整 TODO
- 使用 ` ```codex-progress ` fenced block
```

典型格式如下：

````text
```codex-progress
summary: <一句话摘要>
current: <当前正在做的步骤>
todo:
- [>] <当前步骤>
- [ ] <待做步骤>
- [x] <已完成步骤>
```
````

OpenClaw 侧建议优先读取：

- [`latest-progress.json`](/Users/joe/.local/state/codex-hooks/latest-progress.json)
- [`latest-progress.md`](/Users/joe/.local/state/codex-hooks/latest-progress.md)

如果需要查看某个具体任务，再读取对应 `tasks/<task-id>/progress.*`。

## OpenClaw 集成

如果用户明确要求“使用 Codex 完成任务”，OpenClaw 应优先调用：

```bash
/Users/joe/code/codex_hooks/scripts/dispatch-codex.sh \
  -p "<给 Codex 的任务说明>" \
  -n "<简短任务名>" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --workdir "<项目绝对路径>"
```

推荐的 `-p` 内容要包含：

- 任务目标
- 是否允许直接改代码、建文件、跑验证
- 期望输出
- 默认中文

例如：

```text
在当前工作目录中完成以下任务：<任务目标>。
优先直接做必要的代码修改、文件创建、命令执行和验证。
如果遇到环境限制或权限问题，请明确说明限制，并给出可直接使用的替代结果。
默认使用中文输出中间进度和最终结论。
```

更完整的 OpenClaw 调用规则，请看 [`skills/codex-hooks/SKILL.md`](/Users/joe/code/codex_hooks/skills/codex-hooks/SKILL.md)。
