# CLI 参考

## 用法

```bash
atelier <command> [args...]
```

| 命令 | 说明 |
|------|------|
| `serve [port]` | 启动 HTTP 服务 |
| `tui [agent] [sid]` | 交互式 TUI（历史命令名 `repl` 等价） |
| `run [agent] <prompt>` | 单次执行 |
| `acp [agent]` | 作为 ACP v1 Agent 跑在 stdio 上（见 [acp.md](acp.md)） |
| `a2a [agent] [port]` | 作为 A2A v1 Agent 提供 HTTP 服务（见 [a2a.md](a2a.md)） |

### 全局选项（写在子命令前）

```bash
atelier --model deepseek/deepseek-chat run "你好"
atelier --model deepseek/deepseek-chat --provider local-gateway tui
```

| 选项 | 说明 |
|------|------|
| `--model <id>` | 覆盖本次运行所有 agent 的模型（含没有配置文件时补建的默认 agent）。**同时把 provider 切到 `default`**，因为模型名按 provider 解释；`default` provider 可由 `OPENAI_BASE_URL` / `OPENAI_API_KEY` 环境变量提供（见[配置参考](configuration.md#环境变量)）。也接受 `--model=<id>` |
| `--provider <name>` | 覆盖 provider（可单独用，也可与 `--model` 同用；同用时以它为准） |

两个选项只认子命令之前的位置：子命令之后的参数原样属于该子命令（`run` 的 prompt 可以就以 `--model` 开头）。宿主（网关、代理、编排器）可用 `--model` + 注入环境变量的方式把 atelier 的请求接到自己的端点上。

## serve

```bash
# 默认端口 8080
cli.app serve

# 指定端口
cli.app serve 9000
```

读取 `~/.atelier.toml` 的 `[server]` 配置（host/port/sessionDir/logLevel 等）。

## tui

```bash
# 默认 agent（需配置了 default 或走环境变量）
cli.app tui

# 指定 agent
cli.app tui code-assistant

# 恢复之前会话
cli.app tui code-assistant sess_abc123
```

读取 `~/.atelier.toml` 配置的 agent 和 provider。`repl` 是历史命令名（早期另有行式
REPL，现已移除），与 `tui` 等价；不带子命令直接运行 `cli.app` 也进这里。

首次运行且 `~/.atelier.toml` 不存在时，会自动生成一份带 `default` agent（以及
注释掉的 `[[provider]]` / `[[provider.model]]` 示例）的模板再加载。请求的 agent
或 provider 未定义时不会抛异常栈，而是列出已定义的 agent/provider、给出可直接复制的
启动示例；一个都没有时给出最小配置片段。提示后以非零退出码结束。

要求交互式终端（stdin 是 tty）；非 tty 环境请用 `cli.app run`。

### 斜杠命令

| 命令 | 说明 |
|------|------|
| `/help` | 显示帮助 |
| `/agent [name]` | 切换 Agent（无参=交互选择） |
| `/session new` | 新建会话 |
| `/session list` | 列出所有会话 |
| `/session switch <id>` | 切换会话 |
| `/session export <id> jsonl` | 导出为 JSONL |
| `/session export <id> html` | 导出为 HTML 回放 |
| `/model <name>` | 切换模型 |
| `/models` | 列出配置的所有模型 |
| `/tools` | 列出当前 agent 的可用工具 |
| `/compact` | 手动压缩当前会话（绕过阈值；历史被改写后整份重写落库） |
| `/subagent list \| poll \| start [--remote] <agent> <prompt> \| send <id> <text> \| respond <id> <text> \| close <id>` | 可持续子 Agent |
| `/trust <path>` | 信任目录 |
| `/untrust <path>` | 取消信任 |
| `/new` | 新建会话（= `/session new`） |
| `/clear` | 清空对话历史（不清终端屏幕） |
| `/exit` 或 `/quit` | 退出 |

会话在每次对话轮次后自动持久化到 `~/.atelier/sessions/`。

### 回合进行中的实时反馈

回合跑在后台线程，主线程继续读键盘，因此：

- 工具与 PTC 子调用**正在跑什么、跑了多久**实时显示在会话尾部（活动块：`▶ 工具名 (耗时)`、
  子调用 `↳`、脚本输出 `│ ...`），回合结束即消失（那时会话区已有 `tool→/tool←` 完整记录）；
- 脚本 `println` 与工具进度随事件流实时上屏——不消费事件流的前端在整个回合里只有一个
  读秒，「工具卡住」与「模型在思考」看不出区别；
- 信任闸门的审批是一个**结构化提问**：候选列表画在会话尾部（`→ 允许这一次 / 总是允许 / 拒绝`），
  状态行给一行提示。↑/↓ 移动、回车提交、Esc 取消本次提问（不是退出程序）；多选按空格勾选；
  `ask_user` 的选择与表单同理——文本/数字字段在输入行填，逐字段推进，`bool`/`select`/`multi_select`
  复用同一套候选列表。提问期间按键归提问，打字不会变成新消息。

## run

```bash
# 使用默认 agent
cli.app run "你好，介绍一下你自己"

# 指定 agent
cli.app run code-assistant "审查 src/main.cj"
```

如果第一个参数匹配已注册的 agent 名称，则作为 agent 名；否则作为 prompt 并使用 default agent。

### 机器可读输出（`--json-events`）

```bash
cli.app run --json-events code-assistant "跑一遍测试并修掉失败项"
```

stdout 改为**逐行一个 JSON 对象**（JSONL），人类可读的进度继续走 stderr —— 两边各自独立可解析。

| 行型 | 字段 |
|------|------|
| `agent_start` | `sessionId` |
| `turn_start` | — |
| `message` | `role` / `text` / `stopReason` / `usage{input,output}` |
| `tool_call` | `id` / `name` / `args`（对象）—— 模型**要求**的调用 |
| `tool_start` | `id` / `name` —— **实际开始执行** |
| `tool_result` | `id` / `ok` / `bytes` |
| `turn_end` | `stopReason` / `usage{input,output}` |
| `compaction` | `reason` / `tokensBefore` / `tokensAfter` |
| `agent_end` | — |

消费方注意两点：

- **答案就是最后一条 `message` 行的 `text`**；一条 assistant 消息都没产出时会补发一条兜底
  `message`，因此消费方总能凭它判断"本轮结束了"；
- `tool_call` 与实际执行分开发：被钩子拦掉或在预算外放弃的调用**只有** `tool_call`，
  没有 `tool_start`/`tool_result`（两者一比就知道哪些调用没真正跑）。

字段口径与 harness-bench 的 SessionIR 对齐（`message` / `tool_call` / `tool_result` / `turn_end`），
停止原因沿用 atelier 自己的命名（`end_turn` / `tool_use` / `length` / `error` / `aborted`）。
**不加这个开关时 stdout 仍是纯答案文本**，老用法不受影响。

```bash
# 只看实际执行的工具结果
cli.app run --json-events "跑测试" | jq -c 'select(.type=="tool_result")'
```

### 非交互（headless）

`run` 不读 stdin，也没有提问通道（需要用户拍板的地方一律按「取消」处理，等同拒绝）。无人值守的调用方（CI、评测框架、批处理）用
环境变量在启动期声明可信工作目录，否则 `bash` / `write_file` / `edit_file` 会被信任闸门
一律拒绝（详见 [信任闸门](trust.md) 的「非交互授权」）：

```bash
ATELIER_TRUST_DIR="$PWD" cli.app run "跑一遍测试并修掉失败项"
```

未配置的 agent 会退化成空配置（**没有任何工具**）。headless 使用需要在 `~/.atelier.toml`
里显式声明 agent 与 `tools`，例如：

```toml
[[agent]]
name = "default"
model = "gpt-4o"
tools = ["read_file", "write_file", "edit_file", "bash", "grep", "glob", "todo"]
```

## a2a

以 A2A v1 Agent 身份提供 HTTP 服务。默认独立监听一个端口；也可用
`[a2a].mountToServer = true` 挂进 `serve`，与既有 HTTP 服务共用端口。

```bash
atelier a2a                  # 默认 agent + 默认端口
atelier a2a default 8931     # 指定 agent 与端口
```

启动后对外暴露：

| 路径 | 说明 |
|------|------|
| `/.well-known/agent-card.json` | Agent Card（匿名可读，客户端据此选绑定与凭据类型） |
| `POST /` | JSON-RPC 绑定 |
| `POST /message:send`、`GET /tasks/{id}` 等 | HTTP+JSON 绑定 |

`[a2a]` 配置段：

| 键 | 默认 | 说明 |
|------|------|------|
| `auth` | `false` | 开启 Bearer / API Key 认证 |
| `token` | — | 静态 token（回退环境变量 `ATELIER_A2A_TOKEN`） |
| `apiKeyHeader` | `X-API-Key` | API Key 头名 |
| `listen` | `127.0.0.1` | 监听地址；LB 在别的容器/主机时用 `0.0.0.0` |
| `publicUrl` | 按 `listen` 拼 | 写进卡片的**对外**地址；由 LB 终止 TLS 时必填 |
| `mountToServer` | `false` | 挂进 `serve` 共用端口 |

详细说明（能力矩阵、概念映射、远端子 Agent、LB 部署与 SSE 注意事项）见
《[A2A 接入](a2a.md)》。

## 配置文件

| 路径 | 说明 |
|------|------|
| `~/.atelier.toml` | Agent / Provider / Server / Logging / MCP 配置 |
| `~/.atelier/sessions/` | 会话持久化目录 |
| `~/.atelier/atelier.log` | 日志文件 |
| `~/.agents/skills/<name>/SKILL.md` | Skill 定义 |
