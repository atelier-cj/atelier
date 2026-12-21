package atelier.agent

import std.collection.*
import atelier.message.*
import atelier.provider.*
import atelier.tool.*
import atelier.session.*
import atelier.event.EventStream
import atelier.trust.TrustDecision
import jsonvalue.*

class ProbeDeferredTool <: Tool {
    private let toolName: String
    init(name: String) { this.toolName = name }
    public func name(): String { this.toolName }
    public func description(): String { "probe" }
    public func schema(): JsonValue { JsonValue.Map(HashMap<String, JsonValue>()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        ToolResult("ok", None, false, false)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Parallel }
}

class ActivateProbeTool <: Tool {
    private let names: ArrayList<String>
    init(names: ArrayList<String>) { this.names = names }
    public func name(): String { "activate" }
    public func description(): String { "activate deferred tools" }
    public func schema(): JsonValue { JsonValue.Map(HashMap<String, JsonValue>()) }
    public func execute(ctx: ToolContext, args: JsonValue): ToolResult {
        ToolResult("activated", None, false, false, activatedTools: this.names)
    }
    public func executionMode(): ToolExecutionMode { ToolExecutionMode.Parallel }
}

class ScriptedProtocolProvider <: Provider {
    let caps: ToolProtocolCapabilities
    let responses: ArrayList<AssistantMessage>
    let requests = ArrayList<ChatRequest>()
    var idx: Int64 = 0

    init(caps: ToolProtocolCapabilities, responses: ArrayList<AssistantMessage>) {
        this.caps = caps
        this.responses = responses
    }

    public func name(): String { "scripted" }

    public func toolCapabilities(model: String): ToolProtocolCapabilities {
        this.caps
    }

    private func next(): AssistantMessage {
        let m = if (this.idx < this.responses.size) {
            this.responses[Int64(this.idx)]
        } else {
            AssistantMessage(ContentList.ofText("done"), "m", "p", StopReason.EndTurn,
                TokenUsage(0, 0), 0)
        }
        this.idx++
        m
    }

    public func chat(req: ChatRequest): ChatResponse {
        this.requests.add(req)
        ChatResponse(this.next())
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.requests.add(req)
        let s = EventStream<ChatDelta, AssistantMessage>()
        let msg = this.next()
        s.emit(ChatDelta("", "", Some(msg.stopReason)))
        s.setResult(msg)
        s
    }
}

func sdkFinalMsg(usage!: TokenUsage = TokenUsage(0, 0)): AssistantMessage {
    AssistantMessage(ContentList.ofText("done"), "m", "p", StopReason.EndTurn, usage, 0)
}

func sdkToolCallMsg(callId: String, toolName: String): AssistantMessage {
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.TextBlock("calling"))
    blocks.add(ContentBlock.ToolCall(ToolCallBlock(callId, toolName,
        JsonValue.Map(HashMap<String, JsonValue>()))))
    AssistantMessage(ContentList(blocks), "m", "p", StopReason.ToolUse, TokenUsage(0, 0), 0)
}

func sdkToolCallMsgWithArgs(callId: String, toolName: String, args: JsonValue): AssistantMessage {
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.TextBlock("calling"))
    blocks.add(ContentBlock.ToolCall(ToolCallBlock(callId, toolName, args)))
    AssistantMessage(ContentList(blocks), "m", "p", StopReason.ToolUse, TokenUsage(0, 0), 0)
}

func sdkConfig(toolNames: ArrayList<String>): AgentConfig {
    AgentConfig("sdk", None, "", None, "m", None, toolNames, ArrayList<String>(), 3,
        UInt32(20), Float32(0.7), UInt32(4096), None,
        false, None, UInt32(50), UInt32(30), UInt32(0),
        ArrayList(), None, Int64(0), Int64(0))
}

func sdkSpec(provider: Provider, toolReg: ToolRegistry, caps: ToolProtocolCapabilities,
    deferredNames!: ArrayList<String> = ArrayList<String>(),
    dynamic!: Option<DynamicContextFn> = None,
    stats!: Option<CacheStatsRegistry> = None): HarnessSpec {
    let providerReg = ProviderRegistry()
    providerReg.register("default", provider)
    var spec = HarnessSpec(store: MemorySessionStore(), tools: toolReg, providers: providerReg)
        .withProvider("default", provider)
        .withProtocolCapabilities(caps)
    if (deferredNames.size > 0) { spec = spec.withDeferredTools(deferredNames) }
    match (dynamic) {
        case Some(fn) => spec = spec.withDynamicContext(fn)
        case None => ()
    }
    match (stats) {
        case Some(reg) => spec = spec.withCacheStats(reg)
        case None => ()
    }
    spec
}

func toolNamed(tools: ArrayList<OpenAITool>, name: String): Option<OpenAITool> {
    for (t in tools) {
        if (t.name == name) { return Some(t) }
    }
    None
}

func countToolAdditions(messages: ArrayList<Message>, name: String): Int64 {
    var n = Int64(0)
    for (m in messages) {
        match (m) {
            case sm: SystemMessage =>
                for (b in sm.content.blocks()) {
                    match (b) {
                        case ContentBlock.ToolAdditionBlock(tn) => if (tn == name) { n++ }
                        case _ => ()
                    }
                }
            case _ => ()
        }
    }
    n
}

func countToolReferences(messages: ArrayList<Message>, name: String): Int64 {
    var n = Int64(0)
    for (m in messages) {
        match (m) {
            case tm: ToolResultMessage =>
                for (b in tm.content.blocks()) {
                    match (b) {
                        case ContentBlock.ToolReferenceBlock(tn) => if (tn == name) { n++ }
                        case _ => ()
                    }
                }
            case _ => ()
        }
    }
    n
}

func toolSignature(tools: ArrayList<OpenAITool>): String {
    let sb = StringBuilder()
    for (t in tools) {
        sb.append(t.name + ":" + (if (t.deferLoading) { "1" } else { "0" }) + ";")
    }
    sb.toString()
}

// ==================== 延迟工具加载（SDK opt-in） ====================

@Test
func sdkDeferred_toolAdditionFlowAndFrozenTools() {
    let deferredNames = ArrayList<String>(["deferred_t"])
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("deferred_t"))
    toolReg.register(ActivateProbeTool(deferredNames))
    let caps = ToolProtocolCapabilities(midSystemMessages: true, deferredTools: true)
    let provider = ScriptedProtocolProvider(caps,
        ArrayList<AssistantMessage>([sdkToolCallMsg("c1", "activate"), sdkFinalMsg()]))
    let spec = sdkSpec(provider, toolReg, caps, deferredNames: deferredNames)
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["activate", "deferred_t"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 2)
    let req1 = provider.requests[0]
    let req2 = provider.requests[1]
    match (toolNamed(req1.tools, "deferred_t")) {
        case Some(t) => @Expect(t.deferLoading, true)
        case None => @Fail("deferred_t missing in first request")
    }
    match (toolNamed(req1.tools, "activate")) {
        case Some(t) => @Expect(t.deferLoading, false)
        case None => @Fail("activate missing in first request")
    }
    // run 内 tools 前缀冻结：第二轮的 tools 定义与第一轮逐项一致
    @Expect(toolSignature(req1.tools), toolSignature(req2.tools))
    // 激活写历史：整批结果之后追加一条 ToolAdditionBlock，且不重复
    @Expect(countToolAdditions(req2.messages, "deferred_t"), 1)
}

@Test
func sdkDeferred_defaultOff_keepsLegacyShape() {
    let deferredNames = ArrayList<String>(["deferred_t"])
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("deferred_t"))
    toolReg.register(ActivateProbeTool(deferredNames))
    // provider 声明支持，但宿主开关保持默认全关 → 仍按 conservative 处理
    let providerCaps = ToolProtocolCapabilities(midSystemMessages: true, deferredTools: true,
        toolReferences: true)
    let provider = ScriptedProtocolProvider(providerCaps,
        ArrayList<AssistantMessage>([sdkToolCallMsg("c1", "activate"), sdkFinalMsg()]))
    let spec = sdkSpec(provider, toolReg, ToolProtocolCapabilities(), deferredNames: deferredNames)
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["activate", "deferred_t"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 2)
    let req1 = provider.requests[0]
    let req2 = provider.requests[1]
    match (toolNamed(req1.tools, "deferred_t")) {
        case Some(t) => @Expect(t.deferLoading, false)
        case None => @Fail("deferred_t missing in first request")
    }
    @Expect(countToolAdditions(req2.messages, "deferred_t"), 0)
    @Expect(countToolReferences(req2.messages, "deferred_t"), 0)
}

@Test
func sdkDeferred_toolReferencePath() {
    let deferredNames = ArrayList<String>(["deferred_t"])
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("deferred_t"))
    toolReg.register(ActivateProbeTool(deferredNames))
    let caps = ToolProtocolCapabilities(deferredTools: true, toolReferences: true)
    let provider = ScriptedProtocolProvider(caps,
        ArrayList<AssistantMessage>([sdkToolCallMsg("c1", "activate"), sdkFinalMsg()]))
    let spec = sdkSpec(provider, toolReg, caps, deferredNames: deferredNames)
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["activate", "deferred_t"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 2)
    let req1 = provider.requests[0]
    let req2 = provider.requests[1]
    match (toolNamed(req1.tools, "deferred_t")) {
        case Some(t) => @Expect(t.deferLoading, true)
        case None => @Fail("deferred_t missing in first request")
    }
    @Expect(countToolAdditions(req2.messages, "deferred_t"), 0)
    @Expect(countToolReferences(req2.messages, "deferred_t"), 1)
}

@Test
func sdkDeferred_repeatedActivationDoesNotDuplicateAddition() {
    let deferredNames = ArrayList<String>(["deferred_t"])
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("deferred_t"))
    toolReg.register(ActivateProbeTool(deferredNames))
    let caps = ToolProtocolCapabilities(midSystemMessages: true, deferredTools: true)
    let provider = ScriptedProtocolProvider(caps,
        ArrayList<AssistantMessage>([sdkToolCallMsg("c1", "activate"),
            sdkToolCallMsg("c2", "activate"), sdkFinalMsg()]))
    let spec = sdkSpec(provider, toolReg, caps, deferredNames: deferredNames)
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["activate", "deferred_t"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 3)
    @Expect(countToolAdditions(provider.requests[2].messages, "deferred_t"), 1)
}

// 端到端：真实 load_mcp_toolset 工具在 deferred 模式下返回激活名单，运行时写 ToolAddition
@Test
func sdkDeferred_mcpToolsetEndToEnd() {
    let mcp = McpManager()
    mcp.registerServer(McpServerConfig("github", "stdio", "echo", ""))
    let defs = ArrayList<(String, String)>()
    defs.add(("zeta", "z"))
    defs.add(("alpha", "a"))
    mcp.cacheServerTools("github", defs)

    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("mcp_github_alpha"))
    toolReg.register(ProbeDeferredTool("mcp_github_zeta"))
    toolReg.register(LoadMcpToolsetTool(mcp, toolReg))

    let argsMap = HashMap<String, JsonValue>()
    argsMap["server_id"] = JsonValue.String("github")
    let caps = ToolProtocolCapabilities(midSystemMessages: true, deferredTools: true)
    let provider = ScriptedProtocolProvider(caps,
        ArrayList<AssistantMessage>([
            sdkToolCallMsgWithArgs("c1", "load_mcp_toolset", JsonValue.Map(argsMap)),
            sdkFinalMsg()]))
    let deferredNames = ArrayList<String>(["mcp_*"])
    var spec = sdkSpec(provider, toolReg, caps, deferredNames: deferredNames)
        .withTrustGate({ tool, wd, sid => TrustDecision.Allowed })
    let cfg = sdkConfig(ArrayList<String>(["load_mcp_toolset", "mcp_*"]))
    let runtime = AgentRuntime(spec, cfg)
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 2)
    let req1 = provider.requests[0]
    let req2 = provider.requests[1]
    match (toolNamed(req1.tools, "mcp_github_alpha")) {
        case Some(t) => @Expect(t.deferLoading, true)
        case None => @Fail("mcp_github_alpha missing in first request")
    }
    match (toolNamed(req1.tools, "mcp_github_zeta")) {
        case Some(t) => @Expect(t.deferLoading, true)
        case None => @Fail("mcp_github_zeta missing in first request")
    }
    @Expect(toolSignature(req1.tools), toolSignature(req2.tools))
    @Expect(countToolAdditions(req2.messages, "mcp_github_alpha"), 1)
    @Expect(countToolAdditions(req2.messages, "mcp_github_zeta"), 1)
}

// ==================== 动态尾部上下文 ====================

@Test
func sdkDynamicContext_injectedOncePerRunWhenMidSystemEnabled() {
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("noop"))
    let caps = ToolProtocolCapabilities(midSystemMessages: true)
    let provider = ScriptedProtocolProvider(caps,
        ArrayList<AssistantMessage>([sdkToolCallMsg("c1", "noop"), sdkFinalMsg()]))
    let dynamic: DynamicContextFn = { sid, env, msgs => "dynamic tail" }
    let spec = sdkSpec(provider, toolReg, caps, dynamic: Some(dynamic))
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["noop"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 2)
    @Expect(countSystemText(provider.requests[0].messages, "dynamic tail"), 1)
    @Expect(countSystemText(provider.requests[1].messages, "dynamic tail"), 1)
}

@Test
func sdkDynamicContext_skippedWhenMidSystemDisabled() {
    let toolReg = ToolRegistry()
    toolReg.register(ProbeDeferredTool("noop"))
    let provider = ScriptedProtocolProvider(ToolProtocolCapabilities(midSystemMessages: true),
        ArrayList<AssistantMessage>([sdkFinalMsg()]))
    let dynamic: DynamicContextFn = { sid, env, msgs => "dynamic tail" }
    let spec = sdkSpec(provider, toolReg, ToolProtocolCapabilities(), dynamic: Some(dynamic))
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>(["noop"])))
    runtime.chat(ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])).result()

    @Expect(provider.requests.size, 1)
    @Expect(countSystemText(provider.requests[0].messages, "dynamic tail"), 0)
}

func countSystemText(messages: ArrayList<Message>, text: String): Int64 {
    var n = Int64(0)
    for (m in messages) {
        match (m) {
            case sm: SystemMessage => if (textOfMsg(sm) == text) { n++ }
            case _ => ()
        }
    }
    n
}

// ==================== 缓存观测 ====================

@Test
func sdkCacheStats_accumulatesAcrossResponses() {
    let stats = CacheStatsRegistry()
    let toolReg = ToolRegistry()
    let usage = TokenUsage(100, 10, cacheReadTokens: 40, cacheWriteTokens: 5)
    let provider = ScriptedProtocolProvider(ToolProtocolCapabilities(),
        ArrayList<AssistantMessage>([sdkFinalMsg(usage: usage)]))
    let spec = sdkSpec(provider, toolReg, ToolProtocolCapabilities(), stats: Some(stats))
    let runtime = AgentRuntime(spec, sdkConfig(ArrayList<String>()))
    runtime.chatWithSessionId("s1",
        ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)]),
        SessionEnvironment()).result()

    let total = stats.total()
    @Expect(total.requests, 1)
    @Expect(total.hitTokens, 40)
    @Expect(total.inputTokens, 100)
    @Expect(total.cacheWriteTokens, 5)
    @Expect(total.hitRatePercent(), 40)
    let s1 = stats.forSession("s1")
    @Expect(s1.requests, 1)
    @Expect(s1.hitTokens, 40)
}
