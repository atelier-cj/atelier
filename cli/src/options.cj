package cli

import std.collection.*
import atelier.agent.*

/**
 * 全局命令行选项及其后的命令参数。
 *
 * 选项只认写在子命令前（`atelier --model X run ...`）：子命令之后的位置各有含义
 * （run 的 prompt、tui 的 agent/sid），在那里解释 --model 会吞掉用户正文。
 */
public class CliOptions {
    public var model: String = ""
    public var provider: String = ""
    public var cmd: String = ""
    /** 程序名 + 命令 + 其余参数；与 getCommandLine() 同形，去掉已消费的全局选项。 */
    public var args: ArrayList<String> = ArrayList()
    /** 非空 = 选项用法有误，调用方应报错退出。 */
    public var error: String = ""
    public init() {}
}

/**
 * 解析开头的 `--model <id>` / `--provider <name>`（也接受 `=` 形式）。
 *
 * 只消费子命令前的选项；遇到第一个非选项就停下，其余原样留在 args。
 */
public func parseCliOptions(argv: Array<String>): CliOptions {
    let out = CliOptions()
    let rest = ArrayList<String>()
    if (argv.size > 0) { rest.add(argv[0]) }
    var i: Int64 = 1
    while (i < argv.size) {
        let a = argv[i]
        let isModel = a == "--model" || a.startsWith("--model=")
        let isProvider = a == "--provider" || a.startsWith("--provider=")
        if (!isModel && !isProvider) { break }
        let name = if (isModel) { "--model" } else { "--provider" }
        let value: String
        let eq = name + "="
        if (a.startsWith(eq)) {
            value = a[eq.size..a.size]
            i++
        } else {
            if (i + 1 >= argv.size) {
                out.error = "missing value for " + name
                return out
            }
            value = argv[i + 1]
            i += 2
        }
        if (value == "") {
            out.error = "empty value for " + name
            return out
        }
        if (isModel) { out.model = value } else { out.provider = value }
    }
    while (i < argv.size) { rest.add(argv[i]); i++ }
    out.args = rest
    out.cmd = if (rest.size > 1) { rest[1] } else { "" }
    out
}

/**
 * 覆盖模型时生效的 provider 名。
 *
 * 只给 `--model` 时切到 default provider：模型名是按 provider 解释的，命令行替调用方
 * 换了模型却没换端点会发到错误的服务；宿主把网关地址/密钥注入环境变量后，default
 * provider 恰好就是那份环境配置。`--provider` 显式给了就以它为准。
 */
public func overrideProvider(model: String, provider: String): String {
    if (provider != "") { provider }
    else if (model != "") { "default" }
    else { "" }
}

/**
 * 把命令行的 model/provider 覆盖应用到注册表里的全部 agent 与默认 agent。
 *
 * 覆盖所有已注册 agent（而不只是名为 default 的）：`run [agent]`、TUI 的 /agent、
 * acp/a2a 的 agent 选择都可能挑到别的名字，启动时给了模型就应整份生效。
 * 没有 default 时补建一份带覆盖的默认 agent，让没有配置文件的机器也能直接 run。
 */
public func applyAgentOverrides(reg: AgentRegistry, model: String, provider: String): Unit {
    if (model == "" && provider == "") { return }
    for ((name, cfg) in reg.list()) {
        reg.update(name, withAgentOverrides(cfg, model, provider))
    }
    if (!reg.has("default")) {
        reg.create("default", withAgentOverrides(AgentConfig.default(), model, provider))
    }
}

func withAgentOverrides(cfg: AgentConfig, model: String, provider: String): AgentConfig {
    var next = cfg
    if (provider != "") { next = next.withProvider(provider) }
    if (model != "") { next = next.withModel(model) }
    next
}
