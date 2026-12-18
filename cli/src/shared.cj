package cli

import std.env.*
import std.fs.*
import std.collection.*
import std.sort.*
import stdx.net.http.*
import atelier.agent.*
import atelier.provider.*
import atelier.trust.*
import atelier.a2a.AtelierVersion
import server.*

// 入口（cli.app）与 acp 命令共用的装配助手（自 main.cj 拆出，保持同一包可见性）

public func resolveProviderFor(cfg: AgentConfig, reg: ProviderRegistry): Provider {
    let providerName = match (cfg.provider) { case Some(v) => v; case None => "default" }
    match (reg.get(providerName)) {
        case Some(p) => p
        case None =>
            // Fallback: create from env
            let baseURL = match (getVariable("OPENAI_BASE_URL")) {
                case Some(v) => v; case None => "https://api.openai.com/v1"
            }
            let apiKey = match (getVariable("OPENAI_API_KEY")) {
                case Some(v) => v; case None => ""
            }
            OpenAIProvider(providerName, baseURL, apiKey,
                ensureUserAgent(ArrayList<String>(), AtelierUserAgent))
    }
}

public func serve(handler: AtelierHttpHandler, host: String, port: String): Unit {
    let server = ServerBuilder()
        .addr(host)
        .port(UInt16(parseInt(port)))
        .build()
    handler.registerRoutes(server.distributor)
    println("Atelier HTTP server listening on ${host}:${port}")
    server.serve()
}

public func parseInt(s: String): Int64 {
    var r: Int64 = 0
    for (c in s.toArray()) {
        if (c >= 48 && c <= 57) { r = r * 10 + Int64(c - 48) }
        else { break }
    }
    r
}

/**
 * 当前可执行文件真实路径：Linux `/proc/self/exe` 符号链接递归解析。
 *
 * 解析失败回退 `"atelier.cli"`（依赖 PATH/相对路径）——远程子 Agent 进程由此启动。
 */
public func currentExePath(): String {
    try {
        let p = SymbolicLink.readFrom(Path("/proc/self/exe"), recursive: true)
        if (p.toString() != "") { return p.toString() }
    } catch (_) { () }
    "atelier.cli"
}

// ---------- 非交互信任通道（headless） ----------

/**
 * 解析 `ATELIER_TRUST_DIR`：`:` 分隔的可信工作目录列表。
 *
 * 为什么需要这么一条通道：信任闸门在 `Undecided` 时靠宿主提问（TUI 在输入行回答、
 * ACP 走 elicitation）。无人应答的调用方（CI、评测框架、批处理）没有提问通道 ——
 * 提问按取消处理，判定等同于拒绝，Sequential 工具（bash / write_file / edit_file）在那里
 * 全部不可用。本函数把「哪些目录可信」收敛为启动期的显式声明：只有拉起进程的一方能给出。
 *
 * 规则：`:` 分隔；跳过空白项（`::`、首尾分隔符）；去掉尾随 `/`（根 `/` 保留）；保序去重。
 */
public func parseTrustDirs(raw: String): ArrayList<String> {
    let out = ArrayList<String>()
    for (part in raw.split(":")) {
        var dir = part.trimAscii()
        while (dir.size > 1 && dir.endsWith("/")) {
            dir = dir[0..(dir.size - 1)]
        }
        if (dir == "") { continue }
        var dup = false
        for (d in out) {
            if (d == dir) { dup = true }
        }
        if (!dup) { out.add(dir) }
    }
    out
}

/**
 * 把 `ATELIER_TRUST_DIR` 声明的目录在启动期置为可信，返回实际生效的目录。
 *
 * 只认真实存在的目录：拼错的路径若被静默记下，等于给未来某个同名目录预授权 ——
 * 权限放大不报错，只会在事后变成「这个目录什么时候变可信了」的悬案。
 */
public func applyTrustFromEnv(trustMgr: TrustManager, raw: String): ArrayList<String> {
    let applied = ArrayList<String>()
    for (dir in parseTrustDirs(raw)) {
        if (!exists(Path(dir))) { continue }
        trustMgr.setTrust(dir, TrustState.Trusted)
        applied.add(dir)
    }
    applied
}

// ---------- 非启动命令的快速出口 ----------

/**
 * `--version` / `--help` 该在此处就结束：**不装配运行时、不碰磁盘**。
 *
 * 动机（实测数字）：入口是先装配后分发，于是连 `--version` 都会打开会话库。
 * 打开成本取决于库里遗留 `.mem`（WAL）的数量——288 个时单次 7–9 秒；
 * 而遗留文件恰恰又是「入口提前 return、没走到 close()」留下的，两者互为因果。
 * 探测方给的 RPC 上限通常只有十几秒，这条路径必须降到毫秒级。
 *
 * 返回 `Some(文本)` = 打印后以 0 退出；`None` = 继续按子命令装配。
 */
public func startupOutput(cmd: String): Option<String> {
    match (cmd) {
        case "-v" | "--version" => Some("atelier " + AtelierVersion)
        case "-h" | "--help" => Some(usageText())
        case _ => None
    }
}

/** 用法帮助；`--help` 与未知子命令共用同一份文本（避免两处各写一份逐渐漂移）。 */
public func usageText(): String {
    let b = StringBuilder()
    b.append("Atelier Agent Runtime\n")
    b.append("Usage:\n")
    b.append("  cli.app [--model <id>] [--provider <name>] <command>\n")
    b.append("                                Global options (before the command): override model/provider;\n")
    b.append("                                --model alone uses the default provider\n")
    b.append("  cli.app serve [port]          Start HTTP server\n")
    b.append("  cli.app acp [agent]           Serve as ACP v1 agent over stdio (agent picked at startup)\n")
    b.append("  cli.app a2a [agent] [port]    Serve as A2A v1 agent over HTTP (Agent Card + SSE, default port 8931)\n")
    b.append("  cli.app tui [agent] [sid]     Start interactive TUI (alias: repl; resume session if sid given)\n")
    b.append("  cli.app run [agent] <prompt>  Run single prompt\n")
    b.append("  cli.app --version             Print version\n")
    b.append("\n")
    b.append("TUI slash commands: /help, /agent, /session, /model, /models, /tools, /subagent, /trust, /untrust, /clear, /exit\n")
    b.append("Config: ~/.atelier.toml  — agent, provider, model, server, mcpServer, logging\n")
    b.append("Skills: ~/.agents/skills/<name>/SKILL.md\n")
    b.append("Logs:   ~/.atelier/atelier.log (set [logging] level = \"debug\")\n")
    b.append("Sessions: ~/.atelier/sessions/ (persistent, auto-save after each turn)")
    b.toString()
}

/**
 * 首次启动（`~/.atelier.toml` 不存在）时落盘的模板。
 *
 * 必须自带一个可用的 `default` agent，否则裸启动仍会落到「没有任何 agent」；
 * provider 优先由环境变量（OPENAI_API_KEY / OPENAI_BASE_URL）提供，文件里给出
 * 取消注释即可用的显式 `[[provider]]` 与 `[[provider.model]]` 示例 ——
 * 后者即「模型上下文窗口/完成预算」的可选声明，方便按需调整。
 */
public func defaultConfigText(): String {
    let sb = StringBuilder()
    sb.append("# Atelier 配置文件（首次启动自动生成）\n")
    sb.append("# 默认 agent 已建好；provider 可用环境变量 OPENAI_API_KEY / OPENAI_BASE_URL 提供，\n")
    sb.append("# 也可以取消下面 provider 段落的注释，在文件里显式配置。\n")
    sb.append("\n")
    sb.append("[[agent]]\n")
    sb.append("name = \"default\"\n")
    sb.append("model = \"gpt-4o\"\n")
    sb.append("provider = \"default\"\n")
    sb.append("systemPrompt = \"你是一个有帮助的编程助手。\"\n")
    sb.append("tools = [\"bash\", \"read_file\", \"write_file\", \"edit_file\", \"grep\", \"glob\", \"todo\"]\n")
    sb.append("\n")
    sb.append("# 显式配置 OpenAI 兼容端点（也支持 type = \"anthropic\" / \"ollama\"）\n")
    sb.append("# [[provider]]\n")
    sb.append("# name = \"default\"\n")
    sb.append("# type = \"openai\"\n")
    sb.append("# baseURL = \"https://api.openai.com/v1\"\n")
    sb.append("# apiKey = \"\${OPENAI_API_KEY}\"\n")
    sb.append("\n")
    sb.append("# 端点上的模型事实（可选）：contextWindow 含输入与输出；不声明则回退 provider 自报/内置目录\n")
    sb.append("# [[provider.model]]\n")
    sb.append("# name = \"gpt-4o\"\n")
    sb.append("# contextWindow = 128000\n")
    sb.append("# maxTokens = 16384\n")
    sb.toString()
}

/**
 * 配置文件不存在时写入 [defaultConfigText]；已存在则不动（不覆盖用户改过的文件）。
 * 返回 true 表示这次新建了文件。
 */
public func ensureConfigFile(path: String): Bool {
    if (exists(Path(path))) { return false }
    try {
        File.writeTo(Path(path), defaultConfigText().toArray())
        true
    } catch (e: Exception) {
        eprintln("[atelier] 初始化配置文件失败 (" + path + "): " + e.toString())
        false
    }
}

// ---------- 启动期缺配置的友好提示 ----------
// 直接启动 / tui 不指定 agent 时走 default；配置里没有 default 时此前会从
// ChatTui.init 的 resolveProvider 抛裸异常栈。这里把「缺什么、有什么、怎么启动」说清。

/**
 * 找不到请求的 agent 时的提示。
 *
 * 有已定义的 agent：列出（按名称排序）并给一条能直接复制的启动示例；
 * 一个都没有：给出最小 [[provider]] + [[agent]] 配置片段（以及环境变量启动方式）。
 */
public func formatAgentMissingMessage(program: String, requested: String,
    reg: AgentRegistry, configPath: String): String {
    let exe = if (program == "") { "cli.app" } else { program }
    let sb = StringBuilder()
    sb.append("[atelier] 未找到 agent '" + requested + "'。\n")
    let names = ArrayList<String>()
    for ((n, _) in reg.list()) { names.add(n) }
    if (names.size == 0) {
        sb.append("[atelier] 当前配置里还没有定义任何 agent。请在 " + configPath + " 添加一个 agent 与 provider，例如：\n")
        sb.append("  [[provider]]\n")
        sb.append("  name = \"default\"\n")
        sb.append("  type = \"openai\"\n")
        sb.append("  baseURL = \"https://api.openai.com/v1\"\n")
        sb.append("  apiKey = \"\${OPENAI_API_KEY}\"\n")
        sb.append("\n")
        sb.append("  [[agent]]\n")
        sb.append("  name = \"default\"\n")
        sb.append("  model = \"gpt-4o\"\n")
        sb.append("  provider = \"default\"\n")
        sb.append("[atelier] 也可以用环境变量直接启动：OPENAI_API_KEY=... OPENAI_BASE_URL=... OPENAI_MODEL=... " + exe + " tui\n")
        return sb.toString()
    }
    sort(names)
    sb.append("[atelier] 已定义的 agent（" + names.size.toString() + " 个）：\n")
    for (n in names) {
        match (reg.get(n)) {
            case Some(cfg) =>
                let prov = match (cfg.provider) { case Some(v) => v; case None => "default" }
                sb.append("  - " + n + "  (provider: " + prov + ", model: " + cfg.model + ")\n")
            case None => ()
        }
    }
    let example = names[0]
    sb.append("[atelier] 启动示例：\n")
    sb.append("  " + exe + " tui " + example + "\n")
    sb.append("[atelier] 想直接启动（不指定 agent），请在 " + configPath + " 添加 name = \"default\" 的 [[agent]]：\n")
    match (reg.get(example)) {
        case Some(cfg) =>
            let prov = match (cfg.provider) { case Some(v) => v; case None => "default" }
            sb.append("  [[agent]]\n")
            sb.append("  name = \"default\"\n")
            sb.append("  model = \"" + cfg.model + "\"\n")
            sb.append("  provider = \"" + prov + "\"\n")
        case None => ()
    }
    sb.toString()
}

/**
 * agent 引用的 provider 未定义时的提示：列出已定义的 provider（有的话），
 * 并给出修配置或改用 --provider 的示例；一个 provider 都没有时给最小配置片段。
 */
public func formatProviderMissingMessage(program: String, agentName: String, providerName: String,
    providers: ArrayList<String>, configPath: String): String {
    let exe = if (program == "") { "cli.app" } else { program }
    let sb = StringBuilder()
    sb.append("[atelier] agent '" + agentName + "' 引用的 provider '" + providerName + "' 未定义。\n")
    let names = ArrayList<String>()
    for (p in providers) { names.add(p) }
    sort(names)
    if (names.size == 0) {
        sb.append("[atelier] 当前配置里还没有定义任何 provider。请在 " + configPath + " 添加：\n")
        sb.append("  [[provider]]\n")
        sb.append("  name = \"" + providerName + "\"\n")
        sb.append("  type = \"openai\"\n")
        sb.append("  baseURL = \"https://api.openai.com/v1\"\n")
        sb.append("  apiKey = \"\${OPENAI_API_KEY}\"\n")
        return sb.toString()
    }
    sb.append("[atelier] 已定义的 provider（" + names.size.toString() + " 个）：" +
        String.join(names.toArray(), delimiter: ", ") + "\n")
    sb.append("[atelier] 请在 " + configPath + " 的 [[provider]] 里补上 name = \"" + providerName + "\"，或指定已定义的 provider：\n")
    sb.append("  " + exe + " --provider " + names[0] + " tui " + agentName + "\n")
    sb.toString()
}
