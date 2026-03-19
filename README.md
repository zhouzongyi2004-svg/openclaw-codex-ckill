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

## 文件说明

- [scripts/dispatch-codex.sh](/Users/joe/code/codex_hooks/scripts/dispatch-codex.sh): 任务入口。创建任务目录、写元数据、启动 Codex runner，并在结束后触发通知脚本。
- [scripts/codex_run.py](/Users/joe/code/codex_hooks/scripts/codex_run.py): Codex 运行器。基于 `codex exec --json` 采集事件、线程 id 和最后一条消息。
- `progress.json` / `progress.md`: 当前任务的最新 TODO、当前步骤、最近命令和最新一条 agent 消息，运行中会持续刷新。
- `latest-progress.json` / `latest-progress.md`: 最近一个任务的进度快照，方便 OpenClaw 直接轮询，不必先知道 task id。
- [hooks/notify-agi.sh](/Users/joe/code/codex_hooks/hooks/notify-agi.sh): 完成回调。生成结果文件和 wake 文件，可选调用 `openclaw message send`。
- [scripts/run-codex.sh](/Users/joe/code/codex_hooks/scripts/run-codex.sh): `codex_run.py` 的薄包装。
- [config.env.example](/Users/joe/code/codex_hooks/config.env.example): 示例环境变量配置。
- [skills/codex-hooks/SKILL.md](/Users/joe/code/codex_hooks/skills/codex-hooks/SKILL.md): 推荐给 OpenClaw / Codex 使用的执行规范，格式参考 `claude-code-hooks`，包含默认中文、派发命令、prompt 写法和 TODO 进度协议。

## 安装

确保脚本可执行：

```bash
chmod +x /path/to/repo/scripts/dispatch-codex.sh
chmod +x /path/to/repo/scripts/run-codex.sh
chmod +x /path/to/repo/hooks/notify-agi.sh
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
