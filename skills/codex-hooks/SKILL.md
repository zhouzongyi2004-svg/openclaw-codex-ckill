---
name: codex-hooks
description: 当用户要求“使用 Codex 完成任务”、“让 Codex 在后台执行”、“把编码/修复/分析任务交给 Codex 跑”时使用。使用当前环境中的 codex_hooks 项目，把 Codex 作为异步编码执行器来派发、跟踪 TODO 进度并回收结果。也适用于查看任务状态、progress.json/progress.md、output.txt、result.json、pending-wake.json，以及配置或排查仓库中的 dispatch-codex.sh、codex_run.py、notify-agi.sh、config.env。不要用于简单的一次性 shell 命令或纯阅读任务。
---

# Codex Hooks 技能

这个技能用于指导 OpenClaw 或其他代理正确使用当前环境中已经部署好的 `codex_hooks` 项目，把 Codex 当成一个异步 worker 来执行任务。

## 路径约定

使用这个技能时，不要假设仓库一定部署在某台机器的固定绝对路径下。优先使用以下约定：

- 仓库根目录：`<repo_root>`
- 派发脚本：`<repo_root>/scripts/dispatch-codex.sh`
- 运行器：`<repo_root>/scripts/codex_run.py`
- Hook 脚本：`<repo_root>/hooks/notify-agi.sh`
- 本机配置：`${XDG_CONFIG_HOME:-$HOME/.config}/codex-hooks/config.env`
- 状态目录：`${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks`
- 最近任务进度：
  - `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.json`
  - `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.md`

如果调用方已经知道仓库位置，应先把 `<repo_root>` 替换为实际仓库绝对路径；如果不知道，应先定位仓库，再调用脚本。

## 默认语言

- 默认语言是中文。
- 除非用户明确要求英文或其他语言，否则任务说明、执行中的中间进度、最终结果都优先使用中文。

## 何时使用

当用户出现下列意图时，应使用这个技能：

- “把这个任务交给 Codex 异步执行”
- “让 Codex 在后台跑，完成后再告诉我”
- “用 Codex 去改代码、做分析、生成项目”
- “查看 Codex 任务状态、输出、TODO 进度或结果”
- “配置 Codex hook 与 OpenClaw 的回调关系”

## 核心工作流

1. 调用 `dispatch-codex.sh` 派发任务
2. Codex 在指定项目目录执行任务
3. runner 持续写出 `events.jsonl`、`output.txt`、`progress.json`、`progress.md`
4. 任务结束后，`notify-agi.sh` 写出 `result.json` 和 `pending-wake.json`
5. OpenClaw 或操作者读取状态目录中的结果或最近进度

## 执行策略

这个技能的默认原则是：

- 如果已经确认 Codex 能正常启动并运行，就不要高频轮询任务进程
- 不要每隔几秒反复检查 Codex “是不是做完了”
- 不要在任务执行过程中频繁读取 `output.txt` 或 `events.jsonl`，除非用户明确要求查看中途进展，或者怀疑任务卡住
- 如果用户明确希望随时查看进度，优先读取 `latest-progress.json` 或 `latest-progress.md`

推荐策略：

1. 派发任务
2. 记录 `task_id`
3. 如果已经传了 `--notify-channel` 和 `--notify-target`，就等待完成回调，不再主动轮询
4. 只有在以下情况才去主动检查：
   - 用户明确询问任务进展
   - 长时间没有完成消息，怀疑任务卡住
   - 首次接入时做链路验证
   - 用户希望查看当前 TODO 和步骤

也就是说，在“Codex 运行无误 + 回调链路可用”的前提下，OpenClaw 应把它当成异步 worker，而不是持续轮询的子进程。

## 如何派发任务

基础任务：

```bash
<repo_root>/scripts/dispatch-codex.sh \
  -p "修复这个项目里的测试失败，优先直接修改代码并运行必要验证；默认用中文输出进度和结论。" \
  -n "fix-tests" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --workdir "/absolute/path/to/project"
```

如果需要网页搜索能力：

```bash
<repo_root>/scripts/dispatch-codex.sh \
  -p "分析这个仓库里的线上报错原因，必要时使用搜索查官方文档；默认用中文输出进度和结论。" \
  -n "repo-analysis" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --search \
  --workdir "/absolute/path/to/project"
```

如果需要把完成消息发回指定渠道或原会话，使用：

```bash
<repo_root>/scripts/dispatch-codex.sh \
  -p "修复这个项目里的测试失败，优先直接修改代码并运行必要验证；默认用中文输出进度和结论。" \
  -n "fix-tests" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --notify-channel feishu \
  --notify-target oc_xxx_chat_id \
  --reply-to om_xxx_message_id \
  --thread-id thread_xxx \
  --workdir "/absolute/path/to/project"
```

如果需要给 `codex exec` 透传额外参数，把参数放在 `--` 之后：

```bash
<repo_root>/scripts/dispatch-codex.sh \
  -p "Analyze this repo and summarize the findings in Chinese." \
  -n "repo-analysis" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --workdir "/absolute/path/to/project" \
  -- --model gpt-5
```

## OpenClaw 在用户要求“使用 Codex 完成任务”时该做什么

当用户明确要求用 Codex 异步完成任务时，OpenClaw 应：

1. 识别目标工作目录
2. 组织一段适合直接交给 Codex 的任务 prompt
3. 调用 `dispatch-codex.sh`
4. 记录返回的 `task_id` 和 `task_dir`
5. 根据场景决定是等待回调，还是读取 `latest-progress.*`

OpenClaw 默认应执行的命令模式：

```bash
<repo_root>/scripts/dispatch-codex.sh \
  -p "<给 Codex 的任务说明>" \
  -n "<简短任务名>" \
  --sandbox workspace-write \
  --ask-for-approval never \
  --workdir "<项目绝对路径>"
```

如果当前会话需要接收完成通知，再额外补上：

```bash
--notify-channel <channel> --notify-target <target> [--reply-to <message_id>] [--thread-id <thread_id>]
```

## 传给脚本的 prompt 应怎么写

`-p` 里的内容应聚焦任务本身，而不是重复调度参数。推荐包含这些信息：

- 要完成什么
- 在哪个目录执行
- 是否允许直接改代码、创建文件、运行测试
- 期望输出物是什么
- 结果偏好，例如“默认中文”“简洁汇报”“先修复再解释”

推荐模板：

```text
在当前工作目录中完成以下任务：<任务目标>。
优先直接做必要的代码修改、文件创建、命令执行和验证。
如果遇到环境限制或权限问题，请明确说明限制，并给出可直接使用的替代结果。
默认使用中文输出中间进度和最终结论。
```

更完整的例子：

```text
在当前工作目录中检查并修复测试失败。优先直接修改代码并运行必要的测试或静态检查；如果有多个失败点，先处理阻塞主流程的问题。最终请用中文总结修改内容、验证结果和剩余风险。
```

说明：

- 不需要在 `-p` 中手动拼接 TODO 进度协议，`dispatch-codex.sh` 会自动附加
- TODO、当前步骤、进度文档写入由 `codex_hooks` 负责，不需要 OpenClaw 自己模拟

## 任务状态、进度与结果

每个任务目录位于：

```text
${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/tasks/<task-id>/
```

关键文件说明：

- `meta.json`：任务元信息
- `state.json`：任务状态
- `output.txt`：运行输出
- `events.jsonl`：JSON 事件与运行日志混合流
- `progress.json`：结构化 TODO 进度
- `progress.md`：适合直接展示给人看的进度文档
- `result.json`：完成后的结果
- `pending-wake.json`：完成信号

最近一次任务的快捷入口：

- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest.json`
- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/pending-wake.json`
- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.json`
- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.md`

查看任务中途进展时，优先使用：

```bash
sed -n '1,220p' "${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.md"
```

如果需要结构化读取：

```bash
cat "${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.json"
```

只有在需要深挖运行细节时，才查看：

```bash
tail -n 80 "${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/tasks/<task-id>/output.txt"
tail -n 80 "${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/tasks/<task-id>/events.jsonl"
```

## 与 OpenClaw 的通信方式

这套项目与 OpenClaw 的主要通信方式有三种：

1. 文件通信  
   OpenClaw 读取 `latest-progress.json`、`pending-wake.json` 和对应任务的 `result.json`
2. 可选消息发送  
   hook 在有 `notify_channel + notify_target` 时会调用 `openclaw message send`
3. 任务目录回溯  
   需要排查时，读取 `tasks/<task-id>/...`

如果用户问“怎么让 OpenClaw 使用它”，优先给出这条规则：

- OpenClaw 不要同步等待 Codex
- OpenClaw 负责调用 `dispatch-codex.sh`
- 中途查看进度时，优先读取 `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/latest-progress.json`
- 任务完成后读取 `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/pending-wake.json` 和对应 `result.json`
- 如果希望回到原会话，OpenClaw 在派发任务时必须把当前会话的 `channel`、`target`，以及可用时的 `reply-to`、`thread-id` 一并传给脚本
- 如果通知参数已经传入且回调链路正常，OpenClaw 在派发后就不应持续轮询 Codex 进程

对于飞书中的任务，OpenClaw 应尽量从当前消息上下文中提取：

- `chat_id` -> 作为 `--notify-target`
- `message_id` -> 作为 `--reply-to`
- `thread_id` -> 作为 `--thread-id`（如果存在）

## 进度协议

这个技能依赖 `dispatch-codex.sh` 自动注入的 progress protocol。Codex 在执行第一个命令前，应先输出：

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

要求：

- TODO list 必须始终存在，即使任务很简单，也至少保留 1 项
- 当前步骤变化、计划变化、步骤完成时，重新输出完整 block
- 默认用中文写 `summary`、`current` 和 TODO 文本，除非用户明确要求其他语言

## 配置与排查

优先按下面的通用位置约定排查：

- `<repo_root>/hooks/notify-agi.sh`
- `${XDG_CONFIG_HOME:-$HOME/.config}/codex-hooks/config.env`
- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/tasks/<task-id>/output.txt`
- `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/hook.log`

常见排查顺序：

1. 检查 `dispatch-codex.sh` 是否能正常启动任务
2. 检查 `tasks/<task-id>/progress.json` 是否开始刷新
3. 查看 `tasks/<task-id>/output.txt`
4. 查看 `tasks/<task-id>/events.jsonl`
5. 查看 `${XDG_STATE_HOME:-$HOME/.local/state}/codex-hooks/hook.log`
6. 必要时手动验证 `result.json` 和 `pending-wake.json` 是否写出

## 回答要求

当使用这个技能回复用户时：

- 优先给出可直接执行的命令
- 明确区分“派发任务”“查看进度”“读取结果”“配置 hook”
- 如果用户问 OpenClaw 怎么接，直接说明要调用 `dispatch-codex.sh`，并从状态目录回收进度和结果
- 如果用户问任务中途怎么看，优先指向 `latest-progress.json` 和 `latest-progress.md`
- 如果用户问 prompt 怎么写，直接给出可复用模板
- 如果用户问默认语言，明确说明默认中文
