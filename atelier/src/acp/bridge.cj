package atelier.acp

import std.collection.*
import atelier.util.toJsonString
import std.sync.*
import std.core.Duration
import std.env.getStdErr
import jsonvalue.*
import ystyle::jsonrpc.{Result, JsonRpcError}
import acp.{AcpAgent, PromptContext, SessionInitialState}
import acp.types.*
import acp.transport.StdioTransport
import atelier.agent.*
import atelier.provider.*
import atelier.tool.*
import atelier.interaction.*
import atelier.session.*
import atelier.trust.*
import atelier.skill.*
import atelier.message.{Message, UserMessage, AssistantMessage, ToolResultMessage, ArchiveMessage, ContentList, ToolCallBlock, StopReason, textOfMsg}
import atelier.context.ModelContextRegistry

// ACP 会话的运行时状态（每个 ACP session 一个，生命周期 = session 生命周期）
class HostState {
    public var session: AcpSession
    public var options: AcpConfigOptions
    public var translator = AcpTranslator()
    public var activeRuntime: ?AgentRuntime = None
    // 本回合的失败原因（`TurnEndEvent` / `AgentEndEvent` 的 reason=Failed 时记下）。
    //
    // 失败要交给**协议层**（JSON-RPC error）而不是伪装成 stopReason：ACP v1 的
    // stopReason 只有 end_turn / max_tokens / max_turn_requests / refusal / cancelled，
    // 其中 refusal 专指「因不安全内容拒答」。拿它兜 provider 错误，客户端只能把
    // 「服务端 400 / 网络 / 崩溃」显示成「模型认为你违规」。
    public var lastFailure: ?String = None
    // 本回合/本次 run 的收尾原因（TurnEndEvent / AgentEndEvent 的 reason）。
    // stopReason 的映射以它为准：回合为什么结束 ≠ 模型这条回复怎么停的。
    public var lastReason: ?TurnEndReason = None
    public init(session: AcpSession, options: AcpConfigOptions) {
        this.session = session
        this.options = options
    }
}

// AcpBridge：把 atelier 运行时接入 ACP v1 Agent 侧（stdio）。
// 组装 AcpAgent + 注册全部生命周期回调 + serve()；一个进程服务一个 agent（启动时选定）。
/**
 * 是否向该 Client 下发会话初始配置（config options）。
 *
 * - Client 声明了 `session.configOptions` → 下发；
 * - Client **完全没声明** session 能力 → 仍然下发：这是「未知」，不是「不支持」。
 *   只声明 fs/terminal/auth 的 Client 同样可能依赖 config options 选模型，
 *   不下发会让它们完全拿不到模型选择机制；
 * - Client 声明了 session 但明确不含 configOptions → 不下发（尊重显式声明）。
 */
public func shouldSendConfigOptions(caps: ClientCapabilities): Bool {
    match (caps.session) {
        case Some(s) => s.configOptions.isSome()
        case None => true
    }
}

/**
 * 真正下发给该 Client 的 config options（所有出口共用：session/new、set_config_option 回包）。
 *
 * `shouldSendConfigOptions` 只决定「下不下发整份列表」；单个选项还有自己的能力门控：
 * boolean 型（compaction）在 Client 未声明 `session.configOptions.boolean` 时 MUST NOT 下发
 * （规范原文如此）：未声明意味着对端不保证能渲染/回传该形态，下发出去是 Agent 侧违约。
 *
 * 「Client 完全没声明 session」也不构成下发 boolean 的理由：乐观下发只对 select 成立
 * （它是 config options 的基本形态），boolean 是显式声明的扩展能力。
 */
public func visibleConfigOptions(options: ArrayList<SessionConfigOption>, caps: ClientCapabilities): ArrayList<SessionConfigOption> {
    filterConfigOptionsForClient(options, caps)
}

// 回合/run 的收尾原因是否算失败（判据统一走 reason，不看 stopReason）
func isFailedReason(reason: TurnEndReason): Bool {
    match (reason) {
        case TurnEndReason.Failed => true
        case _ => false
    }
}

// 失败回合的可见说明：优先消息正文（provider 报错原文），空则写明「没有细节」
func failureTextOf(msg: Message): String {
    let t = textOfMsg(msg)
    if (t != "") { t } else { "run ended with reason Failed (no detail in messages)" }
}

// 失败 run 的最后一条有正文的消息（崩溃路径的说明写在消息列表里）
func lastNonEmptyText(messages: ArrayList<Message>): String {
    var i = messages.size - 1
    while (i >= 0) {
        let t = textOfMsg(messages[i])
        if (t != "") { return t }
        i--
    }
    "run ended with reason Failed (no detail in messages)"
}

// 回合收尾 → ACP stopReason（发请求之外的唯一映射处）。
//
// 判据以 reason 为主（**回合**为什么结束），stopReason 只补充「**模型这条回复**怎么停的」：
// - MaxTurnsReached：ACP 有专门的 max_turn_requests；用 end_turn 会让客户端以为任务跑完了
// - 最后一条 assistant 的 Length：输出被截断 → max_tokens
// 失败不在这里表达：stopReason 没有 error 档（refusal 专指内容拒答），
// 失败走 JSON-RPC error（runPromptWithHost 抛给 acp-cj）。
func stopReasonFor(reason: ?TurnEndReason, messages: ArrayList<Message>): String {
    match (reason) {
        case Some(TurnEndReason.MaxTurnsReached) => return StopReasonMaxTurnRequests
        case _ => ()
    }
    var i = messages.size - 1
    while (i >= 0) {
        match (messages[i]) {
            case am: AssistantMessage =>
                match (am.stopReason) {
                    case StopReason.Length => return StopReasonMaxTokens
                    case _ => return StopReasonEndTurn
                }
            case _ => ()
        }
        i--
    }
    StopReasonEndTurn
}

// 重放前读历史：区分「新会话还没有历史」与「已存在的历史读不出来」。
//
// 两者在 store 上都表现为异常（load 找不到就抛），但语义相反：
// 前者正常（刚 session/new 出来的会话本来没有消息），后者是数据问题 —— 当成空历史
// 处理，客户端看到的就是「加载成功、线程一片空白」。
func loadHistoryForReplay(store: SessionStore, atelierId: String): (ArrayList<Message>, ?String) {
    try {
        return (store.load(atelierId), None)
    } catch (e: Exception) {
        // exists 自身失败时按「存在」处理：宁可把原始读取错误报出去，也不要静默吞掉
        let existed = try { store.exists(atelierId) } catch (_: Exception) { true }
        if (!existed) { return (ArrayList<Message>(), None) }
        eprintln("[atelier-acp] session history load failed (session=${atelierId}): ${e.toString()}")
        (ArrayList<Message>(), Some("session history unavailable: ${e.toString()}"))
    }
}

// 审批请求 → 协议 PermissionOption。
//
// optionId 必须与运行时约定一致（allow_once / allow_always / deny，见 UserRequest 的审批选项）；
// kind 是**协议语义**，拒绝类一律 reject_once（Zed 据此决定按钮配色/文案）。
func isApprovalKind(req: UserRequest): Bool {
    match (req.kind) {
        case UserRequestKind.Approval => true
        case _ => false
    }
}

func approvalPermissionOptions(req: UserRequest): ArrayList<PermissionOption> {
    let out = ArrayList<PermissionOption>()
    for (o in req.options) {
        let p = PermissionOption()
        p.optionId = o.id
        p.name = o.label
        p.kind = match (o.id) {
            case "allow_once" => "allow_once"
            case "allow_always" => "allow_always"
            case _ => "reject_once"
        }
        out.add(p)
    }
    out
}

// 权限答复 → UserAnswer：selected 取 optionId；cancelled / 缺 optionId 一律按用户取消
// （与 elicitation 那侧的"拒绝/关闭都算 Cancelled"同一口径）。
func answerFromPermission(req: UserRequest, outcome: RequestPermissionOutcome): UserAnswer {
    if (outcome.outcome != "selected") {
        return UserAnswer(req.id, UserAnswerStatus.Cancelled)
    }
    match (outcome.optionId) {
        case Some(id) =>
            let sel = ArrayList<String>()
            sel.add(id)
            UserAnswer(req.id, UserAnswerStatus.Answered, selected: sel)
        case None => UserAnswer(req.id, UserAnswerStatus.Cancelled)
    }
}

public class AcpBridge {
    private let agent: AcpAgent
    private let agentName: String
    private let baseConfig: AgentConfig
    private let provider: Provider
    // 装配束：本会话宿主与其它宿主共用同一份组件
    private let spec: HarnessSpec
    private let manager: AcpSessionManager
    private let hosts = HashMap<String, HostState>()
    private let hostsLock = Mutex()
    // 统一回合执行（与子 worker 同源）
    private let loop: SessionLoop
    // session/new 钩子链：onNewSession 先于 setInitialSessionState，用于关联刚建的 host
    private var lastNewAcpId: String = ""

    // 默认压缩开关（nested CompactionConfig 优先）
    private func defaultCompaction(): Bool {
        match (this.baseConfig.compaction) {
            case Some(c) => c.enabled
            case None => this.baseConfig.compactionEnabled
        }
    }

    public init(agentName: String, baseConfig: AgentConfig, provider: Provider,
        spec: HarnessSpec, mappingFile: String,
        acpName: String, acpVersion: String) {
        this.agentName = agentName
        this.baseConfig = baseConfig
        this.provider = provider
        this.spec = spec
        this.manager = AcpSessionManager(mappingFile)
        this.loop = SessionLoop(spec)
        this.agent = AcpAgent(StdioTransport(), acpName, acpVersion)
        this.agent.capabilities.loadSession = true
        this.agent.capabilities.sessionCapabilities.list = Some(EmptyCapability())
        this.agent.capabilities.sessionCapabilities.delete = Some(EmptyCapability())
        this.agent.capabilities.sessionCapabilities.resume = Some(EmptyCapability())
        this.agent.capabilities.sessionCapabilities.close = Some(EmptyCapability())
        this.agent.capabilities.sessionCapabilities.additionalDirectories = Some(EmptyCapability())
        this.registerCallbacks()
    }

    // ===================== 生命周期 =====================

    public func serve(): Unit { this.agent.serve() }

    // ===================== 回调注册 =====================

    private func registerCallbacks(): Unit {
        this.agent.setInitialSessionState({ req => this.initialState(req) })
        this.agent.setOnNewSession({ sid, cwd => this.onNewSession(sid, cwd) })
        this.agent.setPromptHandler({ ctx => this.runPrompt(ctx) })
        this.agent.setOnLoadSession({ req, complete, fail => this.onLoadSession(req, complete, fail) })
        this.agent.setOnResumeSession({ req => this.onResumeSession(req) })
        this.agent.setOnListSessions({ req => this.onListSessions(req) })
        this.agent.setOnDeleteSession({ sid => this.onDeleteSession(sid) })
        this.agent.setOnClose({ sid => this.onCloseSession(sid) })
        this.agent.setOnCancel({ sid => this.onCancel(sid) })
        this.agent.setOnSetConfigOption({ sid, req => this.onSetConfigOption(sid, req) })
        this.agent.setOnSetMode({ sid, modeId => false })
    }

    // ===================== 会话生命周期实现 =====================

    // session/new 后续：登记映射并建 host；随后 setInitialSessionState 下发 config options
    private func onNewSession(sid: String, cwd: String): Unit {
        let s = this.manager.newSessionWithId(sid, cwd)
        synchronized(this.hostsLock) {
            this.hosts[sid] = HostState(s, this.buildOptions())
            this.lastNewAcpId = sid
        }
        // 附加工作区根 = 会话级预信任目录（副作用工具直接放行，无需逐次审批；cwd 维持现状走审批）
        match (this.agent.sessionAdditionalDirectories(sid)) {
            case Some(dirs) =>
                for (d in dirs) {
                    this.spec.trust.setSessionTrust(s.atelierId, d, TrustState.Trusted)
                }
            case None => ()
        }
        // 宿主代管 MCP（session/new.mcpServers）：映射并注册进会话共用的 McpManager，
        // 与本地 [[mcpServer]] 同生命周期与工具门控（on-demand 激活）；同名幂等跳过（本地优先）。
        // 连接为异步：MCP 握手不阻塞 session/new 响应（对不可用 server 超时隔离）。
        match (this.agent.sessionMcpServers(sid)) {
            case Some(servers) =>
                spawn {
                    for (ms in servers) {
                        if (this.spec.mcp.hasServer(ms.name)) {
                            logErr("[atelier-acp] client mcp '${ms.name}' 已存在（本地配置优先），跳过")
                            continue
                        }
                        match (acpMcpServerToConfig(ms)) {
                            case Some(cfg) =>
                                this.spec.mcp.addServer(this.spec.tools, cfg)
                                logErr("[atelier-acp] client mcp '${ms.name}' 注册完成（${cfg.transport}）")
                            case None =>
                                logErr("[atelier-acp] client mcp '${ms.name}' 形态不支持（sse/未知）或缺 command/url，跳过")
                        }
                    }
                }
            case None => ()
        }
    }

    // session/new 响应：下发会话初始配置。
    // 判定见 shouldSendConfigOptions：Client 未声明任何 session 能力时**仍然下发**
    // （"未知"不等于"不支持"——Harbor 这类 Client 只声明 fs/terminal/auth，却依赖 config options 选模型）。
    private func initialState(req: NewSessionRequest): ?SessionInitialState {
        if (!shouldSendConfigOptions(this.agent.clientCapabilities)) { return None }
        // onNewSession 钩子先于本钩子执行并登记 host（空 id 时 get 亦返回 None）
        let host: ?HostState = synchronized(this.hostsLock) {
            match (this.hosts.get(this.lastNewAcpId)) {
                case Some(h) => Some(h)
                case None => None
            }
        }
        match (host) {
            case Some(h) =>
                let st = SessionInitialState()
                // boolean 型（compaction）只在 Client 声明了
                // clientCapabilities.session.configOptions.boolean 时才下发：规范是 MUST NOT，
                // select（模型）不受此限——它是 config options 的基本形态。
                st.configOptions = Some(visibleConfigOptions(
                    h.options.optionList(), this.agent.clientCapabilities))
                Some(st)
            case None => None
        }
    }

    // session/load：恢复 host 并重放会话历史（通知全部发出后才 complete）
    private func onLoadSession(req: SessionLifecycleRequest, complete: (JsonValue) -> Unit, fail: (JsonRpcError) -> Unit): Unit {
        let acpId = req.sessionId
        let host = synchronized(this.hostsLock) { this.hosts.get(acpId) }
        match (host) {
            case Some(h) =>
                match (this.replayHistory(acpId, h.session.atelierId)) {
                    case Some(reason) => fail(JsonRpcError(INTERNAL_ERROR, reason))
                    case None => complete(JsonValue.fromObject(LoadSessionResponse()))
                }
            case None =>
                match (this.manager.lookup(acpId)) {
                    case Some(rec) =>
                        let h = HostState(rec, this.buildOptions())
                        synchronized(this.hostsLock) { this.hosts[acpId] = h }
                        match (this.replayHistory(acpId, rec.atelierId)) {
                            case Some(reason) => fail(JsonRpcError(INTERNAL_ERROR, reason))
                            case None => complete(JsonValue.fromObject(LoadSessionResponse()))
                        }
                    case None =>
                        // 未知会话统一 -32002（resource not found）+ data.sessionId；
                        // load 允许从持久化恢复「本进程没见过」的会话，故由这里判定而不是库侧
                        fail(unknownSessionError(acpId))
                }
        }
    }

    // session/resume：恢复运行状态但不重放历史
    private func onResumeSession(req: SessionLifecycleRequest): ?ResumeSessionResponse {
        let acpId = req.sessionId
        match (this.manager.lookup(acpId)) {
            case Some(rec) =>
                let host = synchronized(this.hostsLock) { this.hosts.get(acpId) }
                if (host.isNone()) {
                    let h = HostState(rec, this.buildOptions())
                    synchronized(this.hostsLock) { this.hosts[acpId] = h }
                }
                Some(ResumeSessionResponse())
            case None => None
        }
    }

    // session/list：cwd 过滤（协议语义 = 按会话工作目录筛选）+ cursor 校验。
    // 本 Agent 不分页，任何 cursor 都不是它签发过的 → Err 由 acp 库映射为 -32602。
    private func onListSessions(req: ListSessionsRequest): Result<ListSessionsResponse> {
        // 游标形状先校验：形状不对一律 -32602（ACP-LIST-003）。
        // 不能忽略后照常返回第一页 —— 那会让客户端以为拿到的是「下一页」。
        var after: ?(String, String) = None
        match (req.cursor) {
            case Some(c) =>
                match (decodeSessionCursor(c)) {
                    case Some(k) => after = Some(k)
                    case None => return Result<ListSessionsResponse>.Err("Unknown cursor: ${c}")
                }
            case None => ()
        }
        let (infos, next) = pageSessionInfos(this.manager.list(), req.cwd, after, SessionPageSize)
        let resp = ListSessionsResponse()
        for (info in infos) { resp.sessions.add(info) }
        resp.nextCursor = next
        Result<ListSessionsResponse>.Ok(resp)
    }

    // session/delete：删映射 + 删 atelier 会话
    private func onDeleteSession(acpId: String): Bool {
        match (this.manager.lookup(acpId)) {
            case Some(rec) =>
                try { this.spec.store.delete(rec.atelierId) } catch (_) { () }
                this.manager.deleteMapping(acpId)
                synchronized(this.hostsLock) { this.hosts.remove(acpId) }
                true
            case None => false
        }
    }

    // session/close：取消进行中回合、清运行态（映射保留供 load/resume）
    private func onCloseSession(acpId: String): Unit {
        this.onCancel(acpId)
        synchronized(this.hostsLock) {
            match (this.hosts.get(acpId)) {
                case Some(h) => h.options.reset()
                case None => ()
            }
            this.hosts.remove(acpId)
        }
        this.manager.dropActive(acpId)
    }

    // session/cancel：AcpAgent 置 cancelFlag；回合消费循环经 ctx.isCancelled 触发作废（幂等空实现）
    private func onCancel(acpId: String): Unit { () }

    // session/set_config_option：会话级覆盖（model select / compaction boolean），
    // 非法值返回 None（AcpAgent 回 -32602）；成功响应完整最新列表
    private func onSetConfigOption(acpId: String, req: SetSessionConfigOptionRequest): ?ArrayList<SessionConfigOption> {
        let host = synchronized(this.hostsLock) { this.hosts.get(acpId) }
        match (host) {
            case Some(h) =>
                // 组装协议 value（select 的字符串值 / boolean 开关）
                let jv: ?JsonValue = match (req.boolValue) {
                    case Some(b) => Some(JsonValue.Boolean(b))
                    case None =>
                        match (req.value) {
                            case Some(v) => Some(JsonValue.String(v))
                            case None => None
                        }
                }
                match (jv) {
                    case Some(v) =>
                        if (h.options.setOption(req.configId, v)) {
                            return Some(visibleConfigOptions(
                                h.options.optionList(), this.agent.clientCapabilities))
                        }
                        None
                    case None => None
                }
            case None => None
        }
    }

    // ===================== config options =====================

    private func buildOptions(): AcpConfigOptions {
        AcpConfigOptions(this.modelCandidates(), this.baseConfig.model, this.defaultCompaction())
    }

    // 模型候选：AgentRegistry 出现过的 model ∪ ModelContextRegistry 已知模型（去重由 AcpConfigOptions 完成）
    private func modelCandidates(): ArrayList<String> {
        let out = ArrayList<String>()
        for ((_, cfg) in this.spec.agents.list()) { out.add(cfg.model) }
        // 配置声明过的 + 库内置目录里的（provider 自报的那一层由目录兜底）
        for (m in this.spec.models.list()) { out.add(m) }
        for (m in defaultModelCatalog.names()) { out.add(m) }
        out
    }

    // ===================== prompt 回合 =====================

    private func runPrompt(ctx: PromptContext): PromptResponse {
        // host 兜底：进程重启后 client 先 load 再 prompt（协议路径），此处再兜底一次
        let host = synchronized(this.hostsLock) { this.hosts.get(ctx.sessionId) }
        match (host) {
            case Some(h) => this.runPromptWithHost(ctx, h)
            case None =>
                match (this.manager.lookup(ctx.sessionId)) {
                    case Some(rec) =>
                        let h = HostState(rec, this.buildOptions())
                        synchronized(this.hostsLock) { this.hosts[ctx.sessionId] = h }
                        this.runPromptWithHost(ctx, h)
                    case None =>
                        // acp-cj 侧已先按会话表拦成 -32002，这里是兜底：用错误响应告知
                        // 「这轮没跑」，而不是伪造一个 stopReason 让客户端以为跑完了
                        throw Exception("unknown session: ${ctx.sessionId}")
                }
        }
    }

    private func runPromptWithHost(ctx: PromptContext, host: HostState): PromptResponse {
        let acpId = ctx.sessionId
        let atelierId = host.session.atelierId
        // 1. 会话级覆盖生效的 config（model / compaction）
        let cfg = this.buildConfig(host.options.effectiveModel(), host.options.effectiveCompaction())
        let env = SessionEnvironment(host.session.cwd, HashMap<String, String>())
        let text = ctx.getText()
        let model = host.options.effectiveModel()
        // 记一次活动：刷新 updatedAt、标题为空时补首句（session/list 的排序键与展示名）。
        // 放在回合开始：即使这轮失败/取消，"最近动过这个会话"也是事实。
        this.manager.touch(acpId, sessionTitleOf(text))
        // 2. SessionLoop 统一回合（落库由 loop 完成）
        //
        // **不设加载窗口**：上下文归运行时管（请求前压缩按模型窗口 0.8 触发、工具结果修剪），
        // 与 TUI/REPL 同一口径。这里曾按条数硬切 15 条 —— 那是压缩落地之前的临时手段，
        // 既和压缩重复，又会在「带 tool_calls 的 assistant 与它的结果之间」下刀，
        // 产出 provider 直接判 400 的历史（见 persist.cj 的 truncateMessages 注释）。
        host.lastFailure = None
        host.lastReason = None
        var messages: ArrayList<Message> = ArrayList<Message>()
        try {
            let outcome = this.loop.run(atelierId, text, cfg, this.provider, None, env,
                { => false },
                { => ctx.isCancelled() },
                onEvent: { ev => this.pushEvent(acpId, host, ev, model) },
                parentSession: None,
                askFn: Some({ req: UserRequest => this.answerUserRequest(acpId, req) }))
            messages = outcome.messages
        } catch (e: Exception) {
            eprintln("[atelier-acp] prompt turn failed (session=${atelierId}): ${e.toString()}")
            if (ctx.isCancelled()) { return PromptResponse(StopReasonCancelled) }
            // 异常不是「模型拒答」：抛给 acp-cj 转成 JSON-RPC error，客户端才拿得到原因
            //（ACP 的 stopReason 没有 error 这一档，官方的失败通路就是 error response）
            throw Exception("turn failed: ${e.toString()}")
        }
        // 回合内已判定失败（provider 不可恢复错误 / 预算耗尽 / 运行时崩溃）：
        // 错误响应带上失败说明；用户主动取消不算失败
        match (host.lastFailure) {
            case Some(reason) =>
                if (ctx.isCancelled()) { return PromptResponse(StopReasonCancelled) }
                throw Exception("turn failed: ${reason}")
            case None => ()
        }
        PromptResponse(stopReasonFor(host.lastReason, messages))
    }

    // 回合事件 → session/update 推送 + usage_update（SessionLoop onEvent 钩子）
    private func pushEvent(acpId: String, host: HostState, ev: AgentEvent, model: String): Unit {
        let ups = host.translator.translate(ev)
        for (u in ups) { this.agent.sessionUpdate(acpId, u) }
        match (ev) {
            case e: TurnEndEvent =>
                host.lastReason = Some(e.reason)
                this.emitUsage(acpId, e.message, model)
                // 失败事实就地记下：判据是 reason（stopReason 只描述模型这条回复怎么停的，
                // 表达不了「预算耗尽 / 钩子短路 / 回合上限」这类「回了话但 run 没成功」）
                if (isFailedReason(e.reason)) { host.lastFailure = Some(failureTextOf(e.message)) }
            case e: AgentEndEvent =>
                host.lastReason = Some(e.reason)
                // 崩溃路径没有 TurnEndEvent：run 的收尾原因与末条消息是唯一线索
                if (isFailedReason(e.reason) && host.lastFailure.isNone()) {
                    host.lastFailure = Some(lastNonEmptyText(e.messages))
                }
            case _ => ()
        }
    }

    // 加载会话历史并重放为 session/update 通知（session/load 语义）。
    //
    // 返回 Some(原因) 表示**已存在的历史读不出来**：调用方必须把它变成错误响应。
    // 只打日志后照常 complete，客户端看到的是「加载成功、线程一片空白」——
    // 既看不出是数据坏了，也没机会重试。
    private func replayHistory(acpId: String, atelierId: String): ?String {
        let (msgs, reason) = loadHistoryForReplay(this.spec.store, atelierId)
        match (reason) {
            case Some(msg) => return Some(msg)
            case None => ()
        }
        var msgNo: Int64 = 0
        for (m in msgs) {
            msgNo++
            let mid = "msg_hist_" + msgNo.toString()
            match (m) {
                case um: UserMessage =>
                    let t = textOfMsg(um)
                    if (t != "") {
                        this.agent.sessionUpdate(acpId, SessionUpdate.userMessageChunk(ContentBlock.ofText(t), messageId: Some(mid)))
                    }
                case am: AssistantMessage =>
                    let t = textOfMsg(am)
                    if (t != "") {
                        this.agent.sessionUpdate(acpId, SessionUpdate.agentMessage(t, messageId: Some(mid)))
                    }
                    let calls = am.toolCalls()
                    for (tc in calls) {
                        this.agent.sessionUpdate(acpId, SessionUpdate.toolCall(tc.id, tc.name,
                            kind: Some(toolKindFor(tc.name)),
                            status: Some(ToolStatusCompleted),
                            rawInput: Some(tc.args)))
                    }
                case tr: ToolResultMessage =>
                    this.agent.sessionUpdate(acpId, SessionUpdate.toolCallUpdate(tr.toolCallId,
                        status: Some(if (tr.isError) { ToolStatusFailed } else { ToolStatusCompleted })))
                case _ => ()
            }
        }
        None
    }

    // 回合内 usage_update（provider 报告 inputTokens > 0 时发送）
    private func emitUsage(acpId: String, msg: Message, model: String): Unit {
        match (msg) {
            case am: AssistantMessage =>
                if (am.usage.inputTokens > 0) {
                    // 窗口按「声明 > provider 自报 > 兜底」解析，别用配置表的裸查
                    let size = UInt64(this.spec.resolveModelInfo(
                        providerNameOf(this.baseConfig), model).info.contextWindow)
                    this.agent.sessionUpdate(acpId,
                        SessionUpdate.usageUpdate(UInt64(am.usage.inputTokens), size))
                }
            case _ => ()
        }
    }

    // 结果消息 → ACP stopReason（取最后一条 assistant 的停止原因）

    // ===================== 用户提问（结构化提问 → elicitation） =====================

    // ── 结构化提问（审批 / 选择 / 表单）→ ACP elicitation ──────────────────────
    //
    // 每个字段落成一个**字符串 property**，候选值写进提示正文：不直接映射成 enum/array 属性，
    // 因为那些的构造入口尚未确认（见 docs/plans 的 ACP 勘察笔记）；合法性由 runtime 侧的
    // validateAnswer 把关，因此字符串通道不会放过非法选项。
    //
    // 三种失败区分开（旧实现把它们都折叠成空串）：用户拒绝 → Cancelled；
    // 通道失败/超时/能力未声明 → Cancelled + 留痕（调用方据日志定位，不再"静默未作答"）。
    private func answerUserRequest(acpId: String, req: UserRequest): UserAnswer {
        // 工具审批走协议**原生**通道 session/request_permission：客户端把它渲染成按钮。
        // 塞进 elicitation 表单只能给一个自由文本输入框，用户得手打 allow_once ——
        // 等于把"选择"降级成了"填空"。选择/表单两类没有原生通道，仍走 elicitation。
        if (isApprovalKind(req)) {
            match (this.answerByPermission(acpId, req)) {
                case Some(a) => return a
                // 客户端不支持/反向调用失败：回退表单，别让审批卡死
                case None => ()
            }
        }
        let names = elicitationFieldsOf(req)
        let props = Array<(String, ElicitationPropertySchema)>(names.size,
            repeat: ("", ElicitationPropertySchema.string()))
        let required = ArrayList<String>()
        for (i in 0..names.size) {
            props[i] = (names[Int64(i)], ElicitationPropertySchema.string())
            if (isRequiredField(req, names[Int64(i)])) { required.add(names[Int64(i)]) }
        }
        let schema = ElicitationSchema.of(props, required: Some(required))
        let creq = CreateElicitationRequest.form(acpId, elicitationPromptOf(req), schema)
        match (this.agent.createElicitation(creq, timeout: 5 * Duration.minute)) {
            case Result.Ok(resp) =>
                if (resp.action != ElicitationActionAccept) {
                    return UserAnswer(req.id, UserAnswerStatus.Cancelled)
                }
                return answerFromElicitation(req, resp.content)
            case Result.Err(e) =>
                eprintln("[atelier-acp] elicitation failed, treated as cancelled: ${e.toString()}")
                UserAnswer(req.id, UserAnswerStatus.Cancelled)
        }
    }

    // 审批 → session/request_permission。返回 None = 这条通道不可用（调用方回退 elicitation）。
    //
    // toolCall 带上真实的 toolCallId：客户端据此把卡片对到线程里那条工具调用上，
    // 而不是另开一张孤立的审批卡。
    private func answerByPermission(acpId: String, req: UserRequest): Option<UserAnswer> {
        let tx = ToolCallUpdate()
        tx.toolCallId = req.toolCallId
        tx.title = Some(req.toolName)
        tx.kind = Some(toolKindFor(req.toolName))
        match (req.args) {
            case Some(v) => tx.rawInput = Some(v)
            case None => ()
        }
        match (this.agent.requestPermission(acpId, tx, approvalPermissionOptions(req),
            timeout: 5 * Duration.minute)) {
            case Result.Ok(resp) => Some(answerFromPermission(req, resp.outcome))
            case Result.Err(e) =>
                eprintln("[atelier-acp] request_permission failed, falling back to elicitation: ${e.toString()}")
                None
        }
    }

    // ===================== 配置合成 =====================

    private func buildConfig(model: String, compactionOn: Bool): AgentConfig {
        AgentConfig(
            this.baseConfig.name, this.baseConfig.description,
            this.baseConfig.systemPrompt, this.baseConfig.userPromptTemplate,
            model, this.baseConfig.provider,
            this.baseConfig.tools, this.baseConfig.skills,
            this.baseConfig.mcpCooldownTurns,
            this.baseConfig.maxTurns, this.baseConfig.temperature,
            this.baseConfig.maxOutputTokens, this.baseConfig.thinkingLevel,
            compactionOn,
            this.baseConfig.compaction,
            this.baseConfig.maxToolCalls,
            this.baseConfig.toolTimeout,
            this.baseConfig.minToolInterval,
            this.baseConfig.tags, this.baseConfig.createdBy,
            this.baseConfig.createdAt, this.baseConfig.updatedAt,
            sideEffectToolTimeout: this.baseConfig.sideEffectToolTimeout)
    }
}

// ACP 进程诊断日志：stdout 只允许 ACP 帧，一切日志走 stderr
func logErr(msg: String): Unit {
    try {
        let err = getStdErr()
        err.write((msg + "\n").toArray())
        err.flush()
    } catch (_) { () }
}


// ── 提问 → elicitation 的换算（包级，便于单测）──────────────────────────────

// 需要问哪些字段：审批/选择固定问一个 answer；表单按字段名逐个问
func elicitationFieldsOf(req: UserRequest): ArrayList<String> {
    let out = ArrayList<String>()
    match (req.kind) {
        case UserRequestKind.Form =>
            for (f in req.fields) { out.add(f.name) }
        case _ => out.add("answer")
    }
    if (out.size == 0) { out.add("answer") }
    out
}

func isRequiredField(req: UserRequest, name: String): Bool {
    match (req.kind) {
        case UserRequestKind.Form =>
            for (f in req.fields) {
                if (f.name == name) { return f.required }
            }
            false
        case _ => true
    }
}

// 提示正文：把候选项/字段说明写清楚（字符串通道下，这里是用户唯一的依据）
func elicitationPromptOf(req: UserRequest): String {
    let sb = StringBuilder()
    sb.append(req.message)
    if (req.detail != "") { sb.append("\n" + req.detail) }
    match (req.kind) {
        case UserRequestKind.Approval =>
            sb.append("\n可选值：" + optionIdsOf(req))
        case UserRequestKind.Choice =>
            if (req.multi) {
                sb.append("\n可多选，用逗号分隔。候选：" + optionIdsOf(req))
            } else {
                sb.append("\n候选：" + optionIdsOf(req))
            }
        case UserRequestKind.Form =>
            for (f in req.fields) {
                sb.append("\n- " + f.name)
                if (f.label != f.name) { sb.append("（" + f.label + "）") }
                let isOptionField = match (f.fieldType) {
                    case UserFieldType.Select => true
                    case UserFieldType.MultiSelect => true
                    case _ => false
                }
                if (isOptionField) {
                    sb.append("，候选：" + optionIdsOf(req, f))
                }
            }
        case UserRequestKind.ToolExecution => ()
    }
    sb.toString()
}

func optionIdsOf(req: UserRequest): String {
    let sb = StringBuilder()
    for (i in 0..req.options.size) {
        if (i > 0) { sb.append(", ") }
        sb.append(req.options[Int64(i)].id)
    }
    sb.toString()
}

func optionIdsOf(req: UserRequest, f: UserField): String {
    let sb = StringBuilder()
    for (i in 0..f.options.size) {
        if (i > 0) { sb.append(", ") }
        sb.append(f.options[Int64(i)].id)
    }
    sb.toString()
}

// ACP 答复 → UserAnswer。审批兼容三种历史写法（选项 id / y-a-n / yes-always），
// 其余一律按选项 id 处理，非法值留给 validateAnswer 判定。
func answerFromElicitation(req: UserRequest, content: ?JsonValue): UserAnswer {
    let raw = HashMap<String, String>()
    match (content) {
        case Some(JsonValue.Map(m)) =>
            for (k in m.keys()) {
                match (m.get(k)) {
                    case Some(JsonValue.String(s)) => raw[k] = s
                    case Some(other) => raw[k] = toJsonString(other)
                    case None => ()
                }
            }
        case _ => ()
    }
    match (req.kind) {
        case UserRequestKind.Approval =>
            let sel = ArrayList<String>()
            sel.add(normalizeDecision(raw.get("answer") ?? ""))
            UserAnswer(req.id, UserAnswerStatus.Answered, selected: sel)
        case UserRequestKind.Choice =>
            let sel = ArrayList<String>()
            let text = raw.get("answer") ?? ""
            for (part in text.split(",")) {
                let item = part.trimAscii()
                if (item != "") { sel.add(item) }
            }
            UserAnswer(req.id, UserAnswerStatus.Answered, selected: sel, text: text)
        case UserRequestKind.Form =>
            let values = HashMap<String, JsonValue>()
            for (f in req.fields) {
                match (raw.get(f.name)) {
                    case Some(v) => values[f.name] = JsonValue.String(v)
                    case None => ()
                }
            }
            UserAnswer(req.id, UserAnswerStatus.Answered, values: values)
        case UserRequestKind.ToolExecution =>
            UserAnswer(req.id, UserAnswerStatus.Answered, text: raw.get("answer") ?? "")
    }
}

func normalizeDecision(raw: String): String {
    match (raw) {
        case "a" | "always" | "yes" | "allow_always" => "allow_always"
        case "y" | "once" | "allow_once" => "allow_once"
        case "n" | "no" | "reject" | "deny" => "deny"
        case _ => raw
    }
}
