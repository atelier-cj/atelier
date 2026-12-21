package atelier.agent

import std.collection.*
import atelier.message.*
import atelier.provider.*
import atelier.tool.*
import atelier.trust.*
import atelier.skill.*
import atelier.session.*
import atelier.event.EventStream
import jsonvalue.*

// 可配置协议能力的记录型 provider：验证策略闸门按「宿主开关 ∩ provider 能力」裁决。
class CapabilityProvider <: Provider {
    var caps: ToolProtocolCapabilities
    var lastReq: ?ChatRequest = None
    var callCount: Int64 = 0

    init(caps: ToolProtocolCapabilities) {
        this.caps = caps
    }

    public func name(): String { "cap" }

    public func toolCapabilities(model: String): ToolProtocolCapabilities {
        this.caps
    }

    public func chat(req: ChatRequest): ChatResponse {
        this.lastReq = Some(req)
        this.callCount++
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn,
            TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.lastReq = Some(req)
        this.callCount++
        let s = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn,
            TokenUsage(0, 0), 0)
        s.emit(ChatDelta("", "", Some(StopReason.EndTurn)))
        s.setResult(msg)
        s
    }
}

func emptyReq(msgs: ArrayList<Message>, tools!: ArrayList<OpenAITool> = ArrayList<OpenAITool>(),
    systemPrompt!: String = ""): ChatRequest {
    ChatRequest("model", msgs, 0.7, 100, None, tools, systemPrompt: systemPrompt)
}

func midSystemMsg(): SystemMessage {
    return SystemMessage(ContentList.ofText("dynamic update"), 0)
}

func errorOf(req: ChatRequest, host: ToolProtocolCapabilities, provider: Provider,
    downgrade!: Bool = false): String {
    let wrapped = ProtocolPolicyMiddleware(host, downgradeMidSystem: downgrade).wrap(provider)
    try {
        wrapped.chat(req)
        ""
    } catch (e: Exception) {
        e.message
    }
}

@Test
func protocolPolicy_defaultConservative_rejectsMidSystem() {
    let inner = CapabilityProvider(ToolProtocolCapabilities(midSystemMessages: true))
    let msgs = ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0), midSystemMsg()])
    let err = errorOf(emptyReq(msgs), ToolProtocolCapabilities(), inner)
    @Expect(err.contains("SystemMessage"), true)
    @Expect(err.contains("midSystemMessages"), true)
    @Expect(inner.callCount, 0)
}

@Test
func protocolPolicy_defaultConservative_rejectsToolReference() {
    let inner = CapabilityProvider(ToolProtocolCapabilities(toolReferences: true))
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.TextBlock("loaded"))
    blocks.add(ContentBlock.ToolReferenceBlock("t1"))
    let msgs = ArrayList<Message>([
        UserMessage(ContentList.ofText("hi"), 0),
        ToolResultMessage("c1", "search", ContentList(blocks), false, 0)
    ])
    let err = errorOf(emptyReq(msgs), ToolProtocolCapabilities(), inner)
    @Expect(err.contains("ToolReferenceBlock"), true)
    @Expect(err.contains("toolReferences"), true)
    @Expect(inner.callCount, 0)
}

@Test
func protocolPolicy_defaultConservative_rejectsToolSearchMessages() {
    let inner = CapabilityProvider(ToolProtocolCapabilities(toolSearch: true))
    let msgs = ArrayList<Message>([
        UserMessage(ContentList.ofText("hi"), 0),
        ToolSearchCallMessage("c1", "client", JsonValue.Map(HashMap<String, JsonValue>()))
    ])
    let err = errorOf(emptyReq(msgs), ToolProtocolCapabilities(), inner)
    @Expect(err.contains("ToolSearchCallMessage"), true)
    @Expect(err.contains("toolSearch"), true)
    @Expect(inner.callCount, 0)
}

@Test
func protocolPolicy_defaultConservative_rejectsDeferredTool() {
    let inner = CapabilityProvider(ToolProtocolCapabilities(deferredTools: true))
    let tools = ArrayList<OpenAITool>()
    tools.add(OpenAITool("t1", "d", JsonValue.Map(HashMap<String, JsonValue>()), deferLoading: true))
    let msgs = ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])
    let err = errorOf(emptyReq(msgs, tools: tools), ToolProtocolCapabilities(), inner)
    @Expect(err.contains("defer_loading"), true)
    @Expect(err.contains("deferredTools"), true)
    @Expect(inner.callCount, 0)
}

@Test
func protocolPolicy_defaultConservative_rejectsToolSearchTool() {
    let inner = CapabilityProvider(ToolProtocolCapabilities(toolSearch: true))
    let tools = ArrayList<OpenAITool>()
    tools.add(OpenAITool("tool_search", "d", JsonValue.Map(HashMap<String, JsonValue>()), kind: "tool_search"))
    let msgs = ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0)])
    let err = errorOf(emptyReq(msgs, tools: tools), ToolProtocolCapabilities(), inner)
    @Expect(err.contains("tool_search"), true)
    @Expect(err.contains("toolSearch"), true)
    @Expect(inner.callCount, 0)
}

@Test
func protocolPolicy_intersection_requiresBothHostAndProvider() {
    let msgs = ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0), midSystemMsg()])
    let hostOn = ToolProtocolCapabilities(midSystemMessages: true)

    // 宿主开、provider 关 → 仍按不支持处理
    let providerOff = CapabilityProvider(ToolProtocolCapabilities())
    let err1 = errorOf(emptyReq(msgs), hostOn, providerOff)
    @Expect(err1.contains("midSystemMessages"), true)
    @Expect(providerOff.callCount, 0)

    // 宿主关、provider 开 → 保守默认仍失败
    let providerOn = CapabilityProvider(ToolProtocolCapabilities(midSystemMessages: true))
    let err2 = errorOf(emptyReq(msgs), ToolProtocolCapabilities(), providerOn)
    @Expect(err2.contains("midSystemMessages"), true)
    @Expect(providerOn.callCount, 0)

    // 两者都开 → 放行
    let providerBoth = CapabilityProvider(ToolProtocolCapabilities(midSystemMessages: true))
    let wrapped = ProtocolPolicyMiddleware(hostOn).wrap(providerBoth)
    wrapped.chat(emptyReq(msgs))
    @Expect(providerBoth.callCount, 1)
}

@Test
func protocolPolicy_downgrade_foldsMidSystemTextOnly() {
    let inner = CapabilityProvider(ToolProtocolCapabilities())
    let msgs = ArrayList<Message>([
        UserMessage(ContentList.ofText("hi"), 0),
        midSystemMsg(),
        AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
    ])
    let wrapped = ProtocolPolicyMiddleware(ToolProtocolCapabilities(),
        downgradeMidSystem: true).wrap(inner)
    wrapped.chat(emptyReq(msgs, systemPrompt: "base system"))
    @Expect(inner.callCount, 1)
    match (inner.lastReq) {
        case Some(r) =>
            @Expect(r.systemPrompt.contains("base system"), true)
            @Expect(r.systemPrompt.contains("dynamic update"), true)
            @Expect(r.messages.size, 2)
            for (m in r.messages) {
                match (m) {
                    case _: SystemMessage => @Fail("mid-system should have been folded")
                    case _ => ()
                }
            }
        case None => @Fail("request not forwarded")
    }
}

@Test
func protocolPolicy_downgrade_refusesNonTextSystemBlocks() {
    let inner = CapabilityProvider(ToolProtocolCapabilities())
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.TextBlock("update"))
    blocks.add(ContentBlock.ToolAdditionBlock("t1"))
    let msgs = ArrayList<Message>([
        UserMessage(ContentList.ofText("hi"), 0),
        SystemMessage(ContentList(blocks), 0)
    ])
    let err = errorOf(emptyReq(msgs), ToolProtocolCapabilities(), inner, downgrade: true)
    @Expect(err.contains("cannot downgrade"), true)
    @Expect(err.contains("ToolAdditionBlock"), true)
    @Expect(inner.callCount, 0)
}

// runtime 集成：默认保守策略下，带中途 system 的历史在 provider 入口前被明确拒绝
@Test
func protocolPolicy_runtimeDefaultRejectsMidSystem() {
    let provider = CapabilityProvider(ToolProtocolCapabilities(midSystemMessages: true))
    let spec = HarnessSpec.forTests(provider)
    let runtime = AgentRuntime(spec, AgentConfig.default())
    let msgs = ArrayList<Message>([UserMessage(ContentList.ofText("hi"), 0), midSystemMsg()])
    let result = runtime.chat(msgs).result()
    var sawError = false
    for (m in result) {
        match (m) {
            case am: AssistantMessage =>
                if (textOfMsg(am).contains("protocol policy")) { sawError = true }
            case _ => ()
        }
    }
    @Expect(sawError, true)
    @Expect(provider.callCount, 0)
}
