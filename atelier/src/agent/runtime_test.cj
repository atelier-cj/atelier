package atelier.agent

import jsonvalue.*
import std.collection.*
import std.core.Duration
import std.core.sleep
import std.time.MonoTime
import atelier.message.*
import atelier.provider.*
import atelier.tool.*
import atelier.interaction.*
import atelier.session.*
import atelier.trust.*
import atelier.skill.*
import atelier.event.EventStream
import atelier.context.{DEFAULT_PROMPT_TEMPLATE, CompactionConfig, checkpointBody, globalCompactionLedger}

import atelier.context.CompactionConfig

// 复刻 hook_test.cj 的 FakeProvider：chat 返回固定 end_turn 回复，不真连网络
class StubProvider <: Provider {
    public func name(): String { "stub" }

    public func chat(req: ChatRequest): ChatResponse {
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        ChatResponse(msg)
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

// 简易 mcp 风格工具（名字带 mcp_ 前缀；read_file 模拟非 mcp 工具）
class McpStyleTool <: Tool {
    private let toolName: String
    public init(name: String) { this.toolName = name }
    public func name(): String { this.toolName }
    public func description(): String { "fake mcp tool" }
    public func schema(): JsonValue { JsonValue.Map(HashMap()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult { ToolResult("", None, false, false) }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Parallel }
}

// mcpCooldownTurns=3：激活后 3 轮内活跃，之后进入冷却
// read_* 前缀模式走 `_*` 分支，验证非 mcp 工具不受冷却过滤
func mcpRuntimeConfig(): AgentConfig {
    let tools = ArrayList<String>()
    tools.add("mcp_*")
    tools.add("read_*")
    let skills = ArrayList<String>()
    AgentConfig("t", None, "", None, "m", None, tools, skills, 3,
        UInt32(20), Float32(0.7), UInt32(4096), None,
        false, None, UInt32(50), UInt32(30), UInt32(0),
        ArrayList(), None, Int64(0), Int64(0))
}

func makeMcpRuntime(provider: Provider, hooks: ArrayList<Hook>, mcpManager: McpManager): AgentRuntime {
    let toolReg = ToolRegistry()
    toolReg.register(McpStyleTool("mcp_github_search_repos"))
    toolReg.register(McpStyleTool("read_file"))
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let store = MemorySessionStore()
    testRuntime(mcpRuntimeConfig(), provider, toolReg, store, trustMgr,
        skillReg, agentReg, providerReg, hooks, mcpManager)
}

// beforeTurn hook 捕获 tools 列表
class CaptureToolsHook <: Hook {
    public var seen: ArrayList<OpenAITool> = ArrayList()
    public override func beforeTurn(ctx: HookContext, request: ChatRequest): TurnDecision {
        this.seen = request.tools
        TurnDecision.Continue(request)
    }
}

func runAndCaptureSeen(mcpManager: McpManager): (Bool, Bool) {
    let hook = CaptureToolsHook()
    let hooks = ArrayList<Hook>()
    hooks.add(hook)
    let runtime = makeMcpRuntime(StubProvider(), hooks, mcpManager)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    runtime.chat(msgs).result()
    var foundMcp = false
    var foundPlain = false
    for (t in hook.seen) {
        if (t.name.startsWith("mcp_")) { foundMcp = true }
        if (t.name == "read_file") { foundPlain = true }
    }
    (foundMcp, foundPlain)
}

@Test
func runtime_mcpToolsFilteredWhenInactive() {
    let mcpManager = McpManager()
    mcpManager.registerServer(McpServerConfig("github", "stdio", "echo", ""))
    let tools = ArrayList<(String, String)>()
    tools.add(("search_repos", "desc"))
    mcpManager.cacheServerTools("github", tools)
    let (foundMcp, foundPlain) = runAndCaptureSeen(mcpManager)
    @Expect(foundMcp, false)
    @Expect(foundPlain, true)
}

@Test
func runtime_mcpToolsVisibleAfterActivate() {
    let mcpManager = McpManager()
    mcpManager.registerServer(McpServerConfig("github", "stdio", "echo", ""))
    let tools = ArrayList<(String, String)>()
    tools.add(("search_repos", "desc"))
    mcpManager.cacheServerTools("github", tools)
    mcpManager.activate("github")
    let (foundMcp, foundPlain) = runAndCaptureSeen(mcpManager)
    @Expect(foundMcp, true)
    @Expect(foundPlain, true)
}

@Test
func runtime_mcpToolsCooldownExpired() {
    let mcpManager = McpManager()
    mcpManager.registerServer(McpServerConfig("github", "stdio", "echo", ""))
    let tools = ArrayList<(String, String)>()
    tools.add(("search_repos", "desc"))
    mcpManager.cacheServerTools("github", tools)
    mcpManager.activate("github")
    var i: Int64 = 0
    while (i < 4) { mcpManager.advanceTurn(); i++ }  // config.mcpCooldownTurns = 3
    let (foundMcp, foundPlain) = runAndCaptureSeen(mcpManager)
    @Expect(foundMcp, false)
    @Expect(foundPlain, true)
}

// ---------- 压缩增强集成测试 ----------
// 模型 "m" 未知 → contextWindow = 8192；触发条件 total > reserve 且 total > 8192 - reserve

// chat 返回固定摘要文本并记录子调用（次数 + 请求体）
class StubSummaryProvider <: Provider {
    public var chatCalls: Int64 = 0
    public var lastReq: Option<ChatRequest> = None
    private let summaryText: String
    public init(summaryText: String) { this.summaryText = summaryText }

    public func name(): String { "stub-summary" }

    public func chat(req: ChatRequest): ChatResponse {
        this.chatCalls++
        this.lastReq = Some(req)
        let msg = AssistantMessage(ContentList.ofText(this.summaryText), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        ChatResponse(msg)
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

// 主对话流返回 usage.inputTokens=500000（验证用量优先），chat 返回固定摘要
class StubUsageSummaryProvider <: Provider {
    public var chatCalls: Int64 = 0
    private let summaryText: String
    public init(summaryText: String) { this.summaryText = summaryText }

    public func name(): String { "stub-usage-summary" }

    public func chat(req: ChatRequest): ChatResponse {
        this.chatCalls++
        ChatResponse(AssistantMessage(ContentList.ofText(this.summaryText), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(500000, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

// 流式调用前 N 次报"超上下文窗口"，之后正常；chat 返回固定摘要
class StubOverflowProvider <: Provider {
    public var chatCalls: Int64 = 0
    public var streamCalls: Int64 = 0
    private let overflowTimes: Int64
    private let summaryText: String
    public init(overflowTimes: Int64, summaryText: String) {
        this.overflowTimes = overflowTimes
        this.summaryText = summaryText
    }

    public func name(): String { "stub-overflow" }

    public func chat(req: ChatRequest): ChatResponse {
        this.chatCalls++
        ChatResponse(AssistantMessage(ContentList.ofText(this.summaryText), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.streamCalls++
        if (this.streamCalls <= this.overflowTimes) {
            throw Exception("Error 400: This model's maximum context length is 8192 tokens")
        }
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

func overflowPolicy(maxOverflowRetries: Int64): Option<CompactionConfig> {
    Some(CompactionConfig(true, 0.8, 1024, 0.16, Some(Int64(4)), maxOverflowRetries,
        DEFAULT_PROMPT_TEMPLATE, None, None))
}

// 记录两个通道的请求：主请求（chatStreaming）与摘要子调用（chat）
class StubRecordingProvider <: Provider {
    public var mainReq: Option<ChatRequest> = None
    public var summaryReq: Option<ChatRequest> = None
    public func name(): String { "stub-recording" }
    public func chat(req: ChatRequest): ChatResponse {
        this.summaryReq = Some(req)
        ChatResponse(AssistantMessage(ContentList.ofText("SUM"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.mainReq = Some(req)
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

/**
 * 摘要子调用复用主对话前缀：provider 的前缀缓存按"缓存前缀单元完整匹配"计费
 * （DeepSeek 的硬盘缓存即如此），所以子调用必须带同样的 system 与工具、并把被压区域
 * 原样当作开头消息回放，指令只追加在最后。
 */
@Test
func runtime_summaryCallReusesConversationPrefix() {
    let provider = StubRecordingProvider()
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider)

    // 第一轮：正常请求（它的前缀就是 provider 会落盘的缓存单元）
    let first = ArrayList<Message>()
    first.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    runtime.chat(first).result()

    // 第二轮：同一前缀 + 上一轮用量锚 + 一大段新内容 → 请求前触发压缩
    let sb = StringBuilder()
    var i = 0
    while (i < 4000) {
        sb.append("y")
        i++
    }
    let second = ArrayList<Message>()
    second.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    second.add(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(500000, 0), 0))
    second.add(UserMessage(ContentList.ofText(sb.toString()), 0))
    runtime.chat(second).result()

    match (provider.mainReq) {
        case Some(reqMain) =>
            match (provider.summaryReq) {
                case Some(reqSum) =>

                // 同样的 system 与工具：前缀一致才谈得上命中
                @Expect(reqSum.systemPrompt, reqMain.systemPrompt)
                @Expect(reqSum.tools.size, reqMain.tools.size)
                // 被压区域逐条原样回放（内容与压缩前的历史一致），指令只在最后
                @Expect(reqSum.messages.size >= 2, true)
                var j = 0
                while (j < reqSum.messages.size - 1) {
                    @Expect(textOfMsg(reqSum.messages[j]), textOfMsg(second[j]))
                    j++
                }
                let last = reqSum.messages[reqSum.messages.size - 1]
                match (last) {
                    case um: UserMessage =>
                        // 最后一条是指令本身，不含被压的正文（正文在消息里，不在提示词里）
                        @Expect(textOfMsg(um).contains("这一份检查点") || textOfMsg(um).contains("压缩引擎"), true)
                    case _ => @Fail("expected instruction as final user message")
                }
                case None => @Fail("summary sub-call not issued")
            }
        case None => @Fail("main request not issued")
    }
}

// 溢出恢复：报超窗 → 压掉最大一段头部 → 用新历史重试同一请求，run 正常收尾
@Test
func runtime_overflowRecoveryCompactsAndRetries() {
    let provider = StubOverflowProvider(1, "SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, overflowPolicy(1)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("第一轮的回答"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮的问题"), 0))
    let result = runtime.chat(msgs).result()

    @Expect(provider.streamCalls, Int64(2))     // 失败一次 + 恢复后重试一次
    @Expect(provider.chatCalls, Int64(1))       // 一次摘要子调用
    match (result[0]) {
        case cm: CompactionMessage => @Expect(checkpointBody(cm.summary), "SUM")
        case _ => @Fail("expected CompactionMessage as first message")
    }
    // 恢复成功：不该留 [provider error]
    for (m in result) {
        match (m) {
            case am: AssistantMessage =>
                match (am.stopReason) {
                    case StopReason.Error => @Fail("recovered run should not carry a provider error")
                    case _ => ()
                }
            case _ => ()
        }
    }
}

// 重试预算用完 → 按普通失败收敛（不留半截状态，错误消息进列表）
@Test
func runtime_overflowRecoveryGivesUpAfterBudget() {
    let provider = StubOverflowProvider(99, "SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, overflowPolicy(1)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("第一轮的回答"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮的问题"), 0))
    let result = runtime.chat(msgs).result()

    @Expect(provider.streamCalls, Int64(2))     // 初次 + 一次恢复重试，之后放弃
    @Expect(provider.chatCalls, Int64(1))
    var sawError = false
    for (m in result) {
        match (m) {
            case am: AssistantMessage =>
                match (am.stopReason) {
                    case StopReason.Error => sawError = true
                    case _ => ()
                }
            case _ => ()
        }
    }
    @Expect(sawError, true)
}

// maxOverflowRetries = 0 → 关闭恢复：不花摘要调用，直接失败
@Test
func runtime_overflowRecoveryDisabled() {
    let provider = StubOverflowProvider(99, "SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, overflowPolicy(0)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮的问题"), 0))
    let result = runtime.chat(msgs).result()

    @Expect(provider.streamCalls, Int64(1))
    @Expect(provider.chatCalls, Int64(0))
}

// 超大工具结果：修剪后压力回到阈值内 → 省掉摘要调用；落库的历史保持原样
@Test
func runtime_pruneAvoidsSummaryAndKeepsStoredHistory() {
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider)
    let sb = StringBuilder()
    var i = 0
    while (i < 40000) {
        sb.append("x")
        i++
    }
    let huge = sb.toString()
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("跑个命令"), 0))
    msgs.add(ToolResultMessage("c1", "bash", ContentList.ofText(huge), false, 0))
    msgs.add(UserMessage(ContentList.ofText("继续"), 0))
    let result = runtime.chat(msgs).result()

    // 修剪够了就不摘（摘要子调用次数 0）
    @Expect(provider.chatCalls, Int64(0))
    // 落库/返回的历史里仍是完整输出 —— 修剪只作用于发给模型的那一份
    var keptOriginal = false
    for (m in result) {
        match (m) {
            case tr: ToolResultMessage =>
                if (Int64(textOfMsg(tr).toRuneArray().size) >= Int64(40000)) { keptOriginal = true }
            case _ => ()
        }
    }
    @Expect(keptOriginal, true)
}

// 收集压缩括弧事件
class CompactionEventCollector {
    public let starts = ArrayList<CompactionStartEvent>()
    public let ends = ArrayList<CompactionEndEvent>()
    public init(bus: EventBus) {
        bus.subscribe({ ev =>
            match (ev) {
                case e: CompactionStartEvent => this.starts.add(e)
                case e: CompactionEndEvent => this.ends.add(e)
                case _ => ()
            }
        })
    }
}

// 压力触发：compaction_start / compaction_end 成对，同一 id，替换后消息变少
@Test
func runtime_compactionEmitsBracketedEvents() {
    let bus = EventBus()
    let collector = CompactionEventCollector(bus)
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider,
        eventBus: Some(bus))
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(bigUserMessage())
    runtime.chatWithSessionId("sess_bracket", msgs, SessionEnvironment()).result()

    @Expect(collector.starts.size, Int64(1))
    @Expect(collector.ends.size, Int64(1))
    @Expect(collector.starts[0].compactionId, collector.ends[0].compactionId)
    @Expect(collector.starts[0].trigger, "pressure")
    // 括弧闭合时能看出覆盖了多少
    @Expect(collector.ends[0].messagesAfter < collector.ends[0].messagesBefore, true)
}

// 台账被占（同会话已有压缩在飞）→ 跳过这次压缩：不花摘要调用、不发括弧、历史原样
@Test
func runtime_compactionSkippedWhenAnotherIsInFlight() {
    let bus = EventBus()
    let collector = CompactionEventCollector(bus)
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider,
        eventBus: Some(bus))
    // 模拟另一个 runtime 正在压同一会话
    @Expect(globalCompactionLedger.begin("sess_busy", "cmp_other"), true)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(bigUserMessage())
    let result = runtime.chatWithSessionId("sess_busy", msgs, SessionEnvironment()).result()
    globalCompactionLedger.end("sess_busy")

    @Expect(provider.chatCalls, Int64(0))     // 没有摘
    @Expect(collector.starts.size, Int64(0))  // 也没开括弧（事务没开始）
    var hasCompaction = false
    for (m in result) {
        match (m) {
            case _: CompactionMessage => hasCompaction = true
            case _ => ()
        }
    }
    @Expect(hasCompaction, false)             // 历史原样
}

// 溢出恢复也走括弧，并且**放弃时照样闭合**（after == before，不留悬挂事务）
@Test
func runtime_overflowRecoveryBracketsEvenWhenGivingUp() {
    let bus = EventBus()
    let collector = CompactionEventCollector(bus)
    // 只有一条用户消息 → 溢出恢复压无可压，直接放弃
    let provider = StubOverflowProvider(99, "SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, overflowPolicy(1)), provider, eventBus: Some(bus))
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("唯一的一条"), 0))
    runtime.chatWithSessionId("sess_ov", msgs, SessionEnvironment()).result()

    // 压无可压时事务根本没开始（没有可改写的目标），不该有悬挂的 start
    @Expect(collector.starts.size, Int64(0))
    @Expect(collector.ends.size, Int64(0))
}

// 溢出恢复真的压了：trigger=overflow 的括弧成对闭合
@Test
func runtime_overflowRecoveryEmitsBracketedEvents() {
    let bus = EventBus()
    let collector = CompactionEventCollector(bus)
    let provider = StubOverflowProvider(1, "SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, overflowPolicy(1)), provider, eventBus: Some(bus))
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮的问题"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("回答"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮的问题"), 0))
    runtime.chatWithSessionId("sess_ov2", msgs, SessionEnvironment()).result()

    @Expect(collector.starts.size, Int64(1))
    @Expect(collector.ends.size, Int64(1))
    @Expect(collector.starts[0].trigger, "overflow")
    @Expect(collector.starts[0].compactionId, collector.ends[0].compactionId)
    @Expect(collector.ends[0].messagesAfter < collector.ends[0].messagesBefore, true)
    // 台账已释放：同一会话还能再压
    @Expect(globalCompactionLedger.isOpen("sess_ov2"), false)
}

// ========== 手动压缩（/compact 的库入口） ==========

// 手动入口绕过阈值：历史远低于阈值也照压（这是"手动"的意义），并落台账、发 manual 括弧
@Test
func runtime_compactNow_forcesBelowThreshold() {
    let bus = EventBus()
    let collector = CompactionEventCollector(bus)
    let store = MemorySessionStore()
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider,
        eventBus: Some(bus), sessionStore: store)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("回答"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮"), 0))

    let report = runtime.compactNow("sess_manual", msgs, SessionEnvironment())
    @Expect(report.compacted, true)
    @Expect(report.trigger, "manual")
    @Expect(report.messagesBefore, 3)
    @Expect(report.messagesAfter < report.messagesBefore, true)
    @Expect(provider.chatCalls, Int64(1))
    match (report.messages[0]) {
        case cm: CompactionMessage => @Expect(checkpointBody(cm.summary), "SUM")
        case _ => @Fail("expected CompactionMessage first")
    }
    // 事件括弧：trigger=manual，同一 id 成对
    @Expect(collector.starts.size, Int64(1))
    @Expect(collector.starts[0].trigger, "manual")
    @Expect(collector.starts[0].compactionId, collector.ends[0].compactionId)
    // 台账：一开一合，闭合那条记了真实覆盖量
    let journal = store.loadCompactions("sess_manual")
    @Expect(journal.size, 2)
    @Expect(journal[0].outcome, "open")
    @Expect(journal[0].finishedAt, 0)
    @Expect(journal[1].outcome, "replaced")
    @Expect(journal[1].compactionId, journal[0].compactionId)
    @Expect(journal[1].messagesAfter, report.messagesAfter)
    @Expect(interruptedCompactions(journal).size, 0)
}

// 已在飞（同会话另一次压缩未结束）→ 如实报原因，不动历史、不落台账
@Test
func runtime_compactNow_reportsBusyWithoutTouchingHistory() {
    let store = MemorySessionStore()
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider, sessionStore: store)
    @Expect(globalCompactionLedger.begin("sess_busy2", "cmp_other"), true)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮"), 0))
    let report = runtime.compactNow("sess_busy2", msgs, SessionEnvironment())
    globalCompactionLedger.end("sess_busy2")

    @Expect(report.compacted, false)
    @Expect(report.reason.contains("in flight"), true)
    @Expect(report.messages.size, 2)              // 原样返回
    @Expect(provider.chatCalls, Int64(0))         // 没花摘要调用
    @Expect(store.loadCompactions("sess_busy2").size, 0)
}

// 配置算不出预算（不变量不成立）→ 报原因，不压
@Test
func runtime_compactNow_reportsUnresolvableSpec() {
    let provider = StubSummaryProvider("SUM")
    // 窗口 8192 / 输出预留 4096，余量 65536 → 压力预算为负
    let runtime = makeCompactionRuntime(compactionRuntimeConfig(true, None), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let report = runtime.compactNow("sess_nospec", msgs, SessionEnvironment())
    @Expect(report.compacted, false)
    @Expect(report.reason.contains("headroom") || report.reason.contains("context window"), true)
    @Expect(provider.chatCalls, Int64(0))
}

// retain=0：整段历史换成一份检查点 —— 变短了才算压成
@Test
func runtime_compactNow_replacesWholeHistoryWhenRetainZero() {
    let store = MemorySessionStore()
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 0)), provider, sessionStore: store)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("回答"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮"), 0))
    let report = runtime.compactNow("sess_retain0", msgs, SessionEnvironment())
    @Expect(report.compacted, true)
    @Expect(report.messages.size, 1)
    match (report.messages[0]) {
        case _: CompactionMessage => ()
        case _ => @Fail("expected single checkpoint message")
    }
    @Expect(store.loadCompactions("sess_retain0").size, 2)
}

// 压不成"更短"就不算压成：单条历史换成检查点仍是 1 条 → 如实报 noop，历史原样
@Test
func runtime_compactNow_reportsNoShrink() {
    let store = MemorySessionStore()
    let provider = StubSummaryProvider("SUM")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 0)), provider, sessionStore: store)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("唯一一条"), 0))
    let report = runtime.compactNow("sess_noop", msgs, SessionEnvironment())
    @Expect(report.compacted, false)
    @Expect(report.reason.contains("nothing to compact"), true)
    @Expect(report.messages.size, 1)
    var isCompaction = false
    match (report.messages[0]) {
        case _: CompactionMessage => isCompaction = true
        case _ => ()
    }
    @Expect(isCompaction, false)   // 原样返回，不是被换掉的
    // 台账仍记了这次尝试（一开一合，outcome=noop）
    let journal = store.loadCompactions("sess_noop")
    @Expect(journal.size, 2)
    @Expect(journal[1].outcome, "noop")
}

// 关闭压缩开关 → 手动入口也拒绝（开关是总闸；嵌套配置显式 enabled=false）
@Test
func runtime_compactNow_respectsDisabledSwitch() {
    let provider = StubSummaryProvider("SUM")
    let off = Some(CompactionConfig(false, 0.8, 1024, 0.16, Some(Int64(4)), 1,
        DEFAULT_PROMPT_TEMPLATE, None, None))
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, off), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("第一轮"), 0))
    msgs.add(UserMessage(ContentList.ofText("第二轮"), 0))
    let report = runtime.compactNow("sess_off", msgs, SessionEnvironment())
    @Expect(report.compacted, false)
    @Expect(report.reason, "compaction disabled")
}

// chat 抛异常：验证子调用失败降级为占位符
class StubFailingProvider <: Provider {
    public func name(): String { "stub-failing" }

    public func chat(req: ChatRequest): ChatResponse {
        throw Exception("network down")
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

func compactionRuntimeConfig(compactionEnabled: Bool,
    compaction: Option<CompactionConfig>): AgentConfig {
    AgentConfig("t", None, "", None, "m", None,
        ArrayList(), ArrayList(), Int64(0),
        UInt32(20), Float32(0.7), UInt32(4096), None,
        compactionEnabled, compaction,
        UInt32(50), UInt32(30), UInt32(0),
        ArrayList(), None, Int64(0), Int64(0))
}

// 小窗口部署的压缩策略：W=8192（未知模型兜底）/ O=4096 → messageBudget 4096，
// 余量按容量收紧（默认 65536 会把压力预算压没，此时压缩按设计跳过并留痕）
func smallWindowCompaction(retainTokens!: Int64 = 2000): Option<CompactionConfig> {
    Some(CompactionConfig(true, 0.8, 1024, 0.16, Some(retainTokens), 1,
        DEFAULT_PROMPT_TEMPLATE, None, None))
}

func makeCompactionRuntime(config: AgentConfig, provider: Provider,
    eventBus!: ?EventBus = None, sessionStore!: ?SessionStore = None): AgentRuntime {
    let toolReg = ToolRegistry()
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let store: SessionStore = match (sessionStore) {
        case Some(s) => s
        case None => MemorySessionStore()
    }
    testRuntime(config, provider, toolReg, store, trustMgr,
        skillReg, agentReg, providerReg, ArrayList<Hook>(), SessionEnvironment(),
        McpManager(), eventBus: eventBus)
}

// 约 18000 字符 ≈ 4505 tokens（+5 固定开销），确保 total > 4096 阈值
func bigUserMessage(): UserMessage {
    let sb = StringBuilder()
    var i: Int64 = 0
    while (i < 18000) { sb.append("x"); i++ }
    UserMessage(ContentList.ofText(sb.toString()), 0)
}

func requireCompaction(result: ArrayList<Message>): CompactionMessage {
    match (result[0]) {
        case cm: CompactionMessage => cm
        case _ => @Fail("expected CompactionMessage as first message")
    }
}

// 嵌套配置优先：compactionEnabled=false + compaction=Some(cc) 仍启用；
// reserve/keepRecent 取自 cc（4096/2000），触发后 LLM 摘要子调用成功且 schema 校验通过
@Test
func runtime_compactionSummaryViaLLM() {
    let opts = HashMap<String, JsonValue>()
    let required = ArrayList<JsonValue>()
    required.add(JsonValue.String("goal"))
    opts["required"] = JsonValue.Array(required)
    // W=8192（未知模型兜底）、O=4096 → messageBudget=4096；headroom 1024 → 阈值 min(6553, 3072)=3072
    let cc = CompactionConfig(true, 0.8, 1024, 0.16, Some(Int64(2000)), 1,
        "Summarize: {{conversation}} {{max_tokens}}", Some(JsonValue.Map(opts)), None)
    let summaryText = "{\"goal\":\"test\",\"key_findings\":[]}"
    let provider = StubSummaryProvider(summaryText)
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, Some(cc)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(bigUserMessage())
    let result = runtime.chat(msgs).result()
    @Expect(provider.chatCalls, Int64(1))
    let cm = requireCompaction(result)
    @Expect(checkpointBody(cm.summary), summaryText)
    // 触发点在请求前：首轮还没有 provider 用量可锚，记的是当时的本地估算
    @Expect(cm.tokensBefore, Int64(4505))
    // 子调用请求体：被压区域原样回放 + 末尾追加指令（复用主对话前缀，命中 provider 缓存）
    match (provider.lastReq) {
        case Some(req) =>
            @Expect(req.messages.size >= 2, true)
            // 倒数第二条是被压区域的消息本体，最后一条是指令
            let last = req.messages[req.messages.size - 1]
            match (last) {
                case um: UserMessage => @Expect(textOfMsg(um).contains("Summarize:"), true)
                case _ => @Fail("expected instruction as the final user message")
            }
            // 区域里的第一条就是被压的那段历史本体（18000 字符的输入）
            @Expect(Int64(textOfMsg(req.messages[0]).toRuneArray().size), Int64(18000))
        case None => @Fail("summary sub-call not issued")
    }
}

// schema 校验失败（非 JSON 输出）→ 降级为占位符摘要
@Test
func runtime_compactionSchemaValidationFallback() {
    let opts = HashMap<String, JsonValue>()
    let required = ArrayList<JsonValue>()
    required.add(JsonValue.String("goal"))
    opts["required"] = JsonValue.Array(required)
    // W=8192（未知模型兜底）、O=4096 → messageBudget=4096；headroom 1024 → 阈值 min(6553, 3072)=3072
    let cc = CompactionConfig(true, 0.8, 1024, 0.16, Some(Int64(2000)), 1,
        "Summarize: {{conversation}} {{max_tokens}}", Some(JsonValue.Map(opts)), None)
    let provider = StubSummaryProvider("not-a-json")
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, Some(cc)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(bigUserMessage())
    let result = runtime.chat(msgs).result()
    @Expect(provider.chatCalls, Int64(1))
    let cm = requireCompaction(result)
    @Expect(cm.summary.contains("previous tokens summarized"), true)
}

// 平铺配置路径：compaction=None + compactionEnabled=true，子调用抛异常 → 占位符降级
@Test
func runtime_compactionSubCallFailureFallback() {
    let provider = StubFailingProvider()
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction()), provider)
    let msgs = ArrayList<Message>()
    msgs.add(bigUserMessage())
    let result = runtime.chat(msgs).result()
    let cm = requireCompaction(result)
    @Expect(cm.summary.contains("previous tokens summarized"), true)
}

// 用量优先：以最近一次 provider 报的用量为锚 + 其后新增消息的估算 → 判定下一次请求的压力
@Test
func runtime_compactionUsagePriority() {
    let provider = StubUsageSummaryProvider("{\"goal\":\"test\"}")
    // 保留预算收到 4：两三条小消息全在保留区之外，切点才会落在它们之前
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, smallWindowCompaction(retainTokens: 4)), provider)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    // 上一轮 provider 报过 500000 输入 token：这一轮请求前就该按它判定（本地估算只是兜底）
    msgs.add(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(500000, 0), 0))
    msgs.add(UserMessage(ContentList.ofText("继续"), 0))
    let result = runtime.chat(msgs).result()
    @Expect(provider.chatCalls, Int64(1))
    let cm = requireCompaction(result)
    @Expect(checkpointBody(cm.summary), "{\"goal\":\"test\"}")
    // 锚 + 其后新增消息的估算（不是把整段历史重新估一遍）
    @Expect(cm.tokensBefore > Int64(500000), true)
}

// 不触发：消息远小于阈值 → 消息原样返回（无 CompactionMessage），行为与旧版等价
@Test
func runtime_compactionNoTrigger() {
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(true, None), StubProvider())
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = runtime.chat(msgs).result()
    @Expect(result.size, 2)
    match (result[0]) {
        case _: CompactionMessage => @Fail("no compaction expected")
        case _ => ()
    }
}

// 捕获流中第一个 AgentStartEvent 的 sessionId
func firstStartSessionId(stream: EventStream<AgentEvent, ArrayList<Message>>): String {
    let ev = stream.receive(5 * Duration.second)
    match (ev) {
        case Some(e: AgentStartEvent) => e.sessionId
        case _ => ""
    }
}

// chatWithSessionId 显式 sessionId → AgentStartEvent 必须携带该 id（不再硬编码 sess_0）
@Test
func runtime_chatWithSessionId_usesProvidedId() {
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, None), StubProvider())
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let stream = runtime.chatWithSessionId("sess_custom_1", msgs, SessionEnvironment())
    @Expect(firstStartSessionId(stream), "sess_custom_1")
    stream.result()
}

// 收尾哨兵：回合结束后 runtime 必须 close() 事件流。消费端（SessionLoop）靠它判断
// 「生产端已收尾」，否则生产线程万一没能发出 AgentEndEvent，消费循环会永远空转。
@Test
func runtime_streamClosedAfterTurn() {
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, None), StubProvider())
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let stream = runtime.chatWithSessionId("sess_sentinel_1", msgs, SessionEnvironment())
    stream.result()
    // close() 紧跟 setResult 之后，result() 返回时可能还差几条指令：短轮询等到收尾
    var closed = stream.isClosed()
    var i = 0
    while (!closed && i < 20) {
        sleep(Duration.millisecond * 50)
        closed = stream.isClosed()
        i++
    }
    @Expect(closed, true)
}

// chat() 默认生成 ulid 会话 id（sess_ + ulid），不再使用硬编码 sess_0
@Test
func runtime_chat_defaultSessionIdUlid() {
    let runtime = makeCompactionRuntime(
        compactionRuntimeConfig(false, None), StubProvider())
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let stream = runtime.chat(msgs)
    let id = firstStartSessionId(stream)
    @Expect(id.startsWith("sess_"), true)
    @Expect(id != "sess_0", true)
    @Expect(id.size > "sess_".size, true)
    stream.result()
}

// ========== 会话级取消（阶段 1：供 ACP session/cancel 使用） ==========

// 慢流式 Provider：后台每 100ms 发一个文本 delta，共 40 个（全程约 4s），
// 用于验证取消后 runtime 立即收敛、不等 provider 自然结束
class SlowStreamingProvider <: Provider {
    public var chatStreamCalls: Int64 = 0
    public func name(): String { "stub-slow-stream" }

    public func chat(req: ChatRequest): ChatResponse {
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.chatStreamCalls++
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            var i: Int64 = 0
            while (i < 40) {
                sleep(Duration.millisecond * 100)
                if (!stream.emit(ChatDelta("x", "", None))) { break }
                i++
            }
            let msg = AssistantMessage(ContentList.ofText("done"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
            stream.setResult(msg)
        }
        stream
    }
}

// 首回合返回 ToolUse（调 slow_tool），后续回合返回 EndTurn；记录流式调用次数
class ToolTurnProvider <: Provider {
    public var chatStreamCalls: Int64 = 0
    public func name(): String { "stub-tool-turn" }

    public func chat(req: ChatRequest): ChatResponse {
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.chatStreamCalls++
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            sleep(Duration.millisecond * 20)
            if (this.chatStreamCalls == Int64(1)) {
                // 首回合：请求工具调用
                let args = JsonValue.Map(HashMap<String, JsonValue>())
                let blocks = ArrayList<ContentBlock>()
                blocks.add(ContentBlock.ToolCall(ToolCallBlock("call_1", "slow_tool", args)))
                let msg = AssistantMessage(ContentList(blocks), "", "", StopReason.ToolUse, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            } else {
                let msg = AssistantMessage(ContentList.ofText("final"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            }
        }
        stream
    }
}

// 慢执行工具：Parallel 模式直接放行（不过信任闸门），delayMs 模拟耗时给取消留窗口
class SlowTool <: Tool {
    private let delayMs: Int64
    public init(delayMs: Int64) { this.delayMs = delayMs }
    public func name(): String { "slow_tool" }
    public func description(): String { "slow tool for cancel tests" }
    public func schema(): JsonValue { JsonValue.Map(HashMap<String, JsonValue>()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        sleep(Duration.millisecond * this.delayMs)
        ToolResult("slow done", None, false, false)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Parallel }
}

func makeCancelRuntime(provider: Provider, slowMs: Int64): AgentRuntime {
    let toolReg = ToolRegistry()
    toolReg.register(SlowTool(slowMs))
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let store = MemorySessionStore()
    testRuntime(compactionRuntimeConfig(false, None), provider,
        toolReg, store, trustMgr, skillReg, agentReg, providerReg, McpManager())
}

// 轮询等待 AgentEndEvent（最多 attempts 次 × pollMs），返回是否在限时内结束
func waitAgentEnd(stream: EventStream<AgentEvent, ArrayList<Message>>, attempts: Int64, pollMs: Int64): Bool {
    var i: Int64 = 0
    while (i < attempts) {
        i++
        match (stream.receive(Duration.millisecond * pollMs)) {
            case Some(_: AgentEndEvent) => return true
            case Some(_) => ()
            case None => ()
        }
    }
    false
}

// 流式阶段取消：慢 provider 全程约 4s，取消后 runtime 应在 2s 内收敛（不等待 provider 自然结束）
@Test
func runtime_cancelSession_stopsStreamingPromptly() {
    let provider = SlowStreamingProvider()
    let runtime = makeCancelRuntime(provider, 0)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let stream = runtime.chat(msgs)
    var sid = ""
    match (stream.receive(Duration.millisecond * 1000)) {
        case Some(e: AgentStartEvent) => sid = e.sessionId
        case Some(_) => @Fail("expected AgentStartEvent first")
        case None => @Fail("timeout waiting AgentStartEvent")
    }
    var gotDelta = false
    var i: Int64 = 0
    while (i < 50 && !gotDelta) {
        i++
        match (stream.receive(Duration.millisecond * 100)) {
            case Some(_: MessageUpdateEvent) => gotDelta = true
            case Some(_) => ()
            case None => ()
        }
    }
    @Expect(gotDelta, true)
    let t0 = MonoTime.now()
    runtime.cancelSession(sid)
    let ended = waitAgentEnd(stream, 50, 100)
    let elapsed = MonoTime.now() - t0
    @Expect(ended, true)
    @Expect(elapsed < Duration.millisecond * 2000, true)
    @Expect(provider.chatStreamCalls, Int64(1))
}

// 工具批执行期间取消：工具完成后不得再发起第二轮 provider 请求
@Test
func runtime_cancelSession_stopsBeforeSecondProviderCall() {
    let provider = ToolTurnProvider()
    let runtime = makeCancelRuntime(provider, 500)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("use tool"), 0))
    let stream = runtime.chat(msgs)
    var sid = ""
    var gotMessageEnd = false
    var i: Int64 = 0
    while (i < 60 && (!gotMessageEnd || sid == "")) {
        i++
        match (stream.receive(Duration.millisecond * 100)) {
            case Some(e: AgentStartEvent) => sid = e.sessionId
            case Some(_: MessageEndEvent) => gotMessageEnd = true
            case Some(_) => ()
            case None => ()
        }
    }
    @Expect(gotMessageEnd, true)
    @Expect(sid != "", true)
    runtime.cancelSession(sid)
    let ended = waitAgentEnd(stream, 50, 100)
    @Expect(ended, true)
    @Expect(provider.chatStreamCalls, Int64(1))
}

// 未知会话 / 已结束会话的 cancel 是 no-op，不影响其它运行
@Test
func runtime_cancelSession_unknownOrFinishedNoop() {
    let runtime = makeCancelRuntime(StubProvider(), 0)
    runtime.cancelSession("sess_unknown")
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = runtime.chat(msgs).result()
    @Expect(result.size, 2)
    runtime.cancelSession("sess_unknown")
}

// 工具执行开始/结束事件：批执行前发 ToolExecutionStartEvent、完成后发 ToolExecutionEndEvent
@Test
func runtime_toolExecutionEvents_emittedAroundExecution() {
    let provider = ToolTurnProvider()
    let runtime = makeCancelRuntime(provider, 0)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("use tool"), 0))
    let stream = runtime.chat(msgs)
    var sawStart = false
    var sawEnd = false
    var i: Int64 = 0
    while (i < 100) {
        i++
        match (stream.receive(Duration.millisecond * 100)) {
            case Some(e: ToolExecutionStartEvent) =>
                if (sawEnd) { @Fail("tool start after end") }
                sawStart = true
                @Expect(e.toolCallId, "call_1")
                @Expect(e.toolName, "slow_tool")
            case Some(e: ToolExecutionEndEvent) =>
                if (!sawStart) { @Fail("tool end before start") }
                sawEnd = true
                @Expect(e.toolCallId, "call_1")
                @Expect(e.isError, false)
            case Some(_: AgentEndEvent) => break
            case Some(_) => ()
            case None => ()
        }
    }
    @Expect(sawStart, true)
    @Expect(sawEnd, true)
}

// ---------- 信任闸门审批：走宿主的结构化提问通道 ----------
// Sequential 慢工具：信任 Undecided → NeedsApproval 走审批通道
class SequentialSlowTool <: Tool {
    public func name(): String { "seq_slow_tool" }
    public func description(): String { "sequential slow tool for approval test" }
    public func schema(): JsonValue { JsonValue.Map(HashMap<String, JsonValue>()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        ToolResult("approved run done", None, false, false)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Sequential }
}

// 带参数的 Sequential 工具：审批请求应当把这次调用的参数原样带给宿主
class SequentialArgsTool <: Tool {
    public func name(): String { "seq_args_tool" }
    public func description(): String { "sequential tool with args" }
    public func schema(): JsonValue { JsonValue.Map(HashMap<String, JsonValue>()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        ToolResult("args tool done", None, false, false)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Sequential }
}

// 首回合 ToolUse 调 seq_slow_tool，后续回合 EndTurn（防无限工具循环）
class SeqToolTurnProvider <: Provider {
    public var streamCalls: Int64 = 0
    public func name(): String { "stub-seq-tool" }
    public func chat(req: ChatRequest): ChatResponse {
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.streamCalls++
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            if (this.streamCalls == Int64(1)) {
                let blocks = ArrayList<ContentBlock>()
                blocks.add(ContentBlock.ToolCall(ToolCallBlock("call_a", "seq_slow_tool", JsonValue.Map(HashMap<String, JsonValue>()))))
                let msg = AssistantMessage(ContentList(blocks), "", "", StopReason.ToolUse, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            } else {
                let msg = AssistantMessage(ContentList.ofText("final"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            }
        }
        stream
    }
}

// 首回合带着真实参数调用 seq_args_tool（审批请求要能带回这些参数）
class SeqToolArgsProvider <: Provider {
    public var streamCalls: Int64 = 0
    public func name(): String { "stub-seq-args" }
    public func chat(req: ChatRequest): ChatResponse {
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.streamCalls++
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            if (this.streamCalls == Int64(1)) {
                let args = HashMap<String, JsonValue>()
                args.add("path", JsonValue.String("a.cj"))
                args.add("content", JsonValue.String("hello"))
                let blocks = ArrayList<ContentBlock>()
                blocks.add(ContentBlock.ToolCall(ToolCallBlock("call_a", "seq_args_tool", JsonValue.Map(args))))
                let msg = AssistantMessage(ContentList(blocks), "", "", StopReason.ToolUse, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            } else {
                let msg = AssistantMessage(ContentList.ofText("final"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
                stream.emit(ChatDelta("", "", Some(msg.stopReason)))
                stream.setResult(msg)
            }
        }
        stream
    }
}

// 宿主提问通道的探针：记录被问到的请求（lambda 不能捕获可变局部变量，用对象承载）
class ApprovalRecorder {
    public var asked: Int64 = 0
    public var lastToolName: String = ""
    public var lastToolCallId: String = ""
    // 被批准那一次调用的参数：审批 UI 的全部意义就是让人看清「要执行什么」，
    // 只给工具名等于让人盲签
    public var lastArgs: Option<JsonValue> = None
    public init() {}
}

// 审批结论 → 结构化答复（结论只认选项 id）
func approvalAnswerOf(req: UserRequest, decision: String): UserAnswer {
    let sel = ArrayList<String>()
    sel.add(decision)
    UserAnswer(req.id, UserAnswerStatus.Answered, selected: sel)
}

// 带提问通道的 runtime：信任 Undecided 时审批走这条通道
func makeApprovalRuntime(provider: Provider, decision: String, rec: ApprovalRecorder): AgentRuntime {
    let toolReg = ToolRegistry()
    toolReg.register(SequentialSlowTool())
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let store = MemorySessionStore()
    let askFn: AskFn = { req: UserRequest =>
        rec.asked = rec.asked + 1
        rec.lastToolName = req.toolName
        rec.lastToolCallId = req.toolCallId
        rec.lastArgs = req.args
        approvalAnswerOf(req, decision)
    }
    testRuntime(compactionRuntimeConfig(false, None), provider,
        toolReg, store, trustMgr, skillReg, agentReg, providerReg,
        ArrayList<Hook>(), McpManager(), ask: Some(askFn))
}

// 取 JSON 对象的字符串字段（审批参数的断言用）
func jsonFieldText(v: JsonValue, name: String): String {
    match (v) {
        case JsonValue.Map(m) =>
            match (m.get(name)) {
                case Some(JsonValue.String(s)) => s
                case _ => ""
            }
        case _ => ""
    }
}

// 与 makeApprovalRuntime 同构，但用的是「首回合带参数调用」的 provider 与对应工具
func makeArgsApprovalRuntime(provider: Provider, decision: String, rec: ApprovalRecorder): AgentRuntime {
    let toolReg = ToolRegistry()
    toolReg.register(SequentialArgsTool())
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let askFn: AskFn = { req: UserRequest =>
        rec.asked = rec.asked + 1
        rec.lastToolName = req.toolName
        rec.lastToolCallId = req.toolCallId
        rec.lastArgs = req.args
        approvalAnswerOf(req, decision)
    }
    testRuntime(compactionRuntimeConfig(false, None), provider,
        toolReg, MemorySessionStore(), TrustManager(), SkillRegistry(), AgentRegistry(),
        providerReg, ArrayList<Hook>(), McpManager(), ask: Some(askFn))
}

func approvalRunResult(runtime: AgentRuntime): ArrayList<Message> {
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("go"), 0))
    runtime.chat(msgs).result()
}

// 结果里是否有某段工具结果文本（审批断言的公共部分）
func resultHasText(result: ArrayList<Message>, needle: String): Bool {
    for (m in result) {
        match (m) {
            case tr: ToolResultMessage =>
                for (b in tr.content.blocks()) {
                    match (b) {
                        case ContentBlock.TextBlock(t) =>
                            if (t.contains(needle)) { return true }
                        case _ => ()
                    }
                }
            case _ => ()
        }
    }
    false
}

// allow_once → 工具执行，回合正常收尾；审批请求带上被批准的工具身份
@Test
func runtime_approval_allowOnceRunsTool() {
    let rec = ApprovalRecorder()
    let runtime = makeApprovalRuntime(SeqToolTurnProvider(), "allow_once", rec)
    let result = approvalRunResult(runtime)
    @Expect(rec.asked, 1)
    @Expect(rec.lastToolName, "seq_slow_tool")
    // 审批要能对上「是哪一次调用」：宿主据此把它与具体 tool_call 关联
    @Expect(rec.lastToolCallId, "call_a")
    @Expect(resultHasText(result, "approved run done"), true)
}

// 审批请求必须带上**这次调用要执行什么**：只给工具名，审批 UI 只能显示
// 「Tool 'bash' needs your approval」——信任闸门的意义是让人看清再放行，
// 看不到参数就等于盲签。
@Test
func runtime_approvalRequestCarriesToolArgs() {
    let rec = ApprovalRecorder()
    let runtime = makeArgsApprovalRuntime(SeqToolArgsProvider(), "allow_once", rec)
    let _ = approvalRunResult(runtime)

    @Expect(rec.asked, 1)
    match (rec.lastArgs) {
        case Some(v) =>
            // 参数原样带到宿主：宿主据此渲染「要执行的命令/要写的文件」
            @Expect(jsonFieldText(v, "path"), "a.cj")
            @Expect(jsonFieldText(v, "content"), "hello")
        case None => @Fail("审批请求必须携带被批准调用的参数")
    }
}

// deny → 工具不执行，结果消息带拒绝说明
@Test
func runtime_approval_denySkipsTool() {
    let rec = ApprovalRecorder()
    let runtime = makeApprovalRuntime(SeqToolTurnProvider(), "deny", rec)
    let result = approvalRunResult(runtime)
    @Expect(rec.asked, 1)
    @Expect(resultHasText(result, "denied approval"), true)
}

// 没有提问通道（一次性端点、批处理）→ 审批按取消处理：工具不执行，回合照常收尾
// （不是挂起等人 —— 没人会来答，挂起等于把回合卡死）
@Test
func runtime_withoutAskChannel_deniesAndDoesNotHang() {
    let provider = SeqToolTurnProvider()
    let toolReg = ToolRegistry()
    toolReg.register(SequentialSlowTool())
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let runtime = testRuntime(compactionRuntimeConfig(false, None), provider,
        toolReg, MemorySessionStore(), TrustManager(), SkillRegistry(), AgentRegistry(), providerReg,
        McpManager())
    let result = approvalRunResult(runtime)
    @Expect(resultHasText(result, "denied approval"), true)
}

// ========== ProviderMiddleware：请求级中间件链（wrap 顺序/透传/零行为变化） ==========

// 计数中间件：wrap 次数 + 委托请求计数（chatStreaming 每请求一次）
class CountingMiddleware <: ProviderMiddleware {
    public var wraps: Int64 = 0
    public var streamCalls: Int64 = 0
    public var chatCalls: Int64 = 0
    public func wrap(provider: Provider): Provider {
        this.wraps++
        CountingWrapper(this, provider)
    }
}

class CountingWrapper <: Provider {
    private let outer: CountingMiddleware
    private let inner: Provider
    public init(outer: CountingMiddleware, inner: Provider) {
        this.outer = outer
        this.inner = inner
    }
    public func name(): String { this.inner.name() }
    public func chat(req: ChatRequest): ChatResponse {
        this.outer.chatCalls++
        this.inner.chat(req)
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.outer.streamCalls++
        this.inner.chatStreaming(req)
    }
}

@Test
public func runtime_middlewaresWrappedInOrderAndApplied() {
    let inner = StubProvider()
    let m1 = CountingMiddleware()
    let m2 = CountingMiddleware()
    let mws = ArrayList<ProviderMiddleware>()
    mws.add(m1)
    mws.add(m2)
    let toolReg = ToolRegistry()
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", inner)
    let store = MemorySessionStore()
    let mcpMgr = McpManager()
    let runtime = testRuntime(subConfig(), inner, toolReg, store, trustMgr,
        skillReg, agentReg, providerReg, ArrayList<Hook>(),
        SessionEnvironment(), mcpMgr, middlewares: mws)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = runtime.chat(msgs).result()
    @Expect(result.size >= Int64(1), true)
    // 两个中间件均被 wrap；请求确实穿过包装链
    @Expect(m1.wraps, Int64(1))
    @Expect(m2.wraps, Int64(1))
    @Expect(m1.streamCalls >= Int64(1), true)
    @Expect(m2.streamCalls >= Int64(1), true)
    @Expect(m1.chatCalls >= Int64(0), true)
}

// SessionLoop 下传 middlewares（子 agent/ACP 桥回合生效）
@Test
public func sessionLoop_forwardsMiddlewares() {
    let inner = StubProvider()
    let mw = CountingMiddleware()
    let mws = ArrayList<ProviderMiddleware>()
    mws.add(mw)
    let toolReg = ToolRegistry()
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", inner)
    let store = MemorySessionStore()
    let mcpMgr = McpManager()
    let loop = testSessionLoop(toolReg, trustMgr, skillReg, agentReg, providerReg, store, mcpMgr,
        middlewares: mws)
    let cfg = subConfig()
    let outcome = loop.run("sess_mw", "你好", cfg, inner, None, SessionEnvironment(),
        { => false }, { => false })
    @Expect(outcome.messages.size >= Int64(1), true)
    @Expect(mw.wraps, Int64(1))
    @Expect(mw.streamCalls >= Int64(1), true)
}

// ========== 可扩展性：入口级定制（AgentRuntime open 化；SessionLoop.run 因可选参限制不可 open，定制走构造/参数注入） ==========

class TrackingRuntime <: AgentRuntime {
    public var chatCalls: Int64 = 0
    public init(config: AgentConfig, provider: Provider,
        toolReg: ToolRegistry, store: SessionStore,
        trustMgr: TrustManager, skillReg: SkillRegistry,
        agentReg: AgentRegistry, providerReg: ProviderRegistry,
        mcpMgr: McpManager) {
        super(testSpec(toolReg, trustMgr, skillReg, agentReg, providerReg, store, mcpMgr)
            .withProvider(providerNameOf(config), provider), config)
    }
    public override func chat(messages: ArrayList<Message>): EventStream<AgentEvent, ArrayList<Message>> {
        this.chatCalls++
        super.chat(messages)
    }
}

@Test
public func runtime_openSubclassOverridesEntry() {
    let inner = StubProvider()
    let toolReg = ToolRegistry()
    let trustMgr = TrustManager()
    let skillReg = SkillRegistry()
    let agentReg = AgentRegistry()
    let providerReg = ProviderRegistry()
    providerReg.register("default", inner)
    let store = MemorySessionStore()
    let rt = TrackingRuntime(subConfig(), inner, toolReg, store, trustMgr,
        skillReg, agentReg, providerReg, McpManager())
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = rt.chat(msgs).result()
    @Expect(rt.chatCalls, Int64(1))
    @Expect(result.size >= Int64(1), true)
}

// ═══════ 失败路径必须能被消费端看见 ═══════════════════════════════
// 这两条路径此前只 emit 事件、没把消息放进 currentMessages；消费端只从
// result() 读消息，于是错误被完全吞掉——交互前端表现为「跑完什么都没显示」。

/** chatStreaming 以错误收场：复刻连接建立失败 / 流读取中断（如 Socket is closed）。 */
class StubStreamFailingProvider <: Provider {
    public func name(): String { "stub-stream-failing" }

    public func chat(req: ChatRequest): ChatResponse {
        throw Exception("stream failed")
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        stream.setError(Exception("Socket is closed."))
        stream
    }
}

/** 在 beforeTurn 直接短路。 */
class StubShortCircuitHook <: Hook {
    public override func beforeTurn(ctx: HookContext, request: ChatRequest): TurnDecision {
        TurnDecision.ShortCircuit("blocked by policy")
    }
}

func assistantTextOf(m: Message): String {
    match (m) {
        case am: AssistantMessage =>
            let sb = StringBuilder()
            for (b in am.content.blocks()) {
                match (b) { case ContentBlock.TextBlock(t) => sb.append(t); case _ => () }
            }
            sb.toString()
        case _ => ""
    }
}

func anyAssistantTextContains(messages: ArrayList<Message>, needle: String): Bool {
    for (m in messages) {
        if (assistantTextOf(m).contains(needle)) { return true }
    }
    false
}

@Test
func runtime_providerFailureIsVisibleInMessages() {
    let provider = StubStreamFailingProvider()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let runtime = testRuntime(mcpRuntimeConfig(), provider, ToolRegistry(),
        MemorySessionStore(), TrustManager(), SkillRegistry(), AgentRegistry(),
        providerReg, ArrayList<Hook>(), McpManager())

    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = runtime.chat(msgs).result()

    @Assert(anyAssistantTextContains(result, "Socket is closed"))
}

@Test
func runtime_shortCircuitIsVisibleInMessages() {
    let hooks = ArrayList<Hook>()
    hooks.add(StubShortCircuitHook())
    let provider = StubProvider()
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let runtime = testRuntime(mcpRuntimeConfig(), provider, ToolRegistry(),
        MemorySessionStore(), TrustManager(), SkillRegistry(), AgentRegistry(),
        providerReg, hooks, McpManager())

    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    let result = runtime.chat(msgs).result()

    @Assert(anyAssistantTextContains(result, "short-circuited"))
}

// 挂起型宿主：askFn 恒返回 Pending（AG-UI 这类「本次 run 收尾、答复下次带回」的宿主）
func makePendingApprovalRuntime(provider: Provider, rec: ApprovalRecorder): AgentRuntime {
    let toolReg = ToolRegistry()
    toolReg.register(SequentialArgsTool())
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    let askFn: AskFn = { req: UserRequest =>
        rec.asked = rec.asked + 1
        rec.lastToolName = req.toolName
        rec.lastToolCallId = req.toolCallId
        rec.lastArgs = req.args
        UserAnswer(req.id, UserAnswerStatus.Pending)
    }
    testRuntime(compactionRuntimeConfig(false, None), provider,
        toolReg, MemorySessionStore(), TrustManager(), SkillRegistry(), AgentRegistry(),
        providerReg, ArrayList<Hook>(), McpManager(), ask: Some(askFn))
}

// 挂起时必须把**原始提问**带出来，而不只是一句提示语：
// 协议适配层（AgUiTranslator）靠它生成答复契约 responseSchema。只带 message 的话，
// 前端知道「要输入」，但字段名/类型/必填全靠猜——建不出正确的表单。
// 这条盯的是「提问 → 挂起事件」的接线：类型齐了但中途丢掉，前端一样是瞎的。
@Test
func runtime_suspendCarriesOriginalRequest() {
    let rec = ApprovalRecorder()
    let runtime = makePendingApprovalRuntime(SeqToolArgsProvider(), rec)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("go"), 0))
    let stream = runtime.chat(msgs)

    var seen: Option<ExternalRequest> = None
    var done = false
    while (!done) {
        match (stream.receive(Duration.second)) {
            case Some(ev) =>
                match (ev) {
                    case se: SuspendEvent =>
                        if (se.requests.size > 0) { seen = Some(se.requests[0]) }
                    case _ => ()
                }
            case None => if (stream.isClosed()) { done = true }
        }
    }
    let _ = stream.result()

    match (seen) {
        case Some(req) =>
            // 挂起请求要能对上具体工具调用（前端据此把答复与 tool_call 关联）
            @Expect(req.reason, "confirmation")
            @Expect(req.toolCallId, "call_a")
            // 关键：原始提问在，且带着审批所需的候选与参数
            match (req.request) {
                case Some(ur) =>
                    @Expect(ur.kindName(), "approval")
                    @Expect(ur.options.size, 3)
                    @Expect(ur.toolName, "seq_args_tool")
                    match (ur.args) {
                        case Some(v) => @Expect(jsonFieldText(v, "path"), "a.cj")
                        case None => @Fail("提问里应当带着被审批的参数")
                    }
                case None => @Fail("挂起请求必须携带原始提问（否则前端建不出答复契约）")
            }
        case None => @Fail("应当收到 SuspendEvent")
    }
}

class CaptureSystemPromptHook <: Hook {
    public var seen: String = ""

    public override func beforeTurn(ctx: HookContext, request: ChatRequest): TurnDecision {
        this.seen = request.systemPrompt
        TurnDecision.Continue(request)
    }
}

@Test
func runtime_systemPromptIncludesMcpCatalog() {
    // MCP 服务目录是第一层渐进披露：没有它，模型不知道有 load_mcp_toolset 可用。
    let mcpManager = McpManager()
    mcpManager.registerServer(McpServerConfig("github", "stdio", "echo", ""))
    let tools = ArrayList<(String, String)>()
    tools.add(("search_repos", "搜索仓库"))
    mcpManager.cacheServerTools("github", tools)
    let hook = CaptureSystemPromptHook()
    let hooks = ArrayList<Hook>()
    hooks.add(hook)
    let runtime = makeMcpRuntime(StubProvider(), hooks, mcpManager)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("hi"), 0))
    runtime.chat(msgs).result()
    @Expect(hook.seen.contains("[可用 MCP 服务]"), true)
    @Expect(hook.seen.contains("github"), true)
    @Expect(hook.seen.contains("search_repos"), true)
}
