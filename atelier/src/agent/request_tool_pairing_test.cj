package atelier.agent

/*
 * 发出去的请求必须满足「工具结果都有主」的不变式（见 history_invariant.cj ②）。
 *
 * 历史是**宿主的持久化输入**：补齐缺失结果（加法）可以直接写进历史，但剔除无主结果
 * （减法）只能作用于发出去的这一份 —— 运行时替宿主删数据，等于把一次历史改写缺陷
 * 静默抹平，宿主的会话里会凭空少掉一条工具输出。
 *
 * 这两条契约在这里钉住：请求里没有孤儿；返回给宿主的历史原样保留。
 */

import std.collection.*
import jsonvalue.*
import atelier.message.*
import atelier.provider.*
import atelier.tool.*
import atelier.session.*
import atelier.trust.*
import atelier.skill.*
import atelier.event.EventStream

// 记录 provider 实际收到的消息（断言请求形态）
class CapturingProvider <: Provider {
    public var lastMessages = ArrayList<Message>()
    public func name(): String { "capture" }
    public func chat(req: ChatRequest): ChatResponse {
        this.lastMessages = req.messages
        ChatResponse(AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.lastMessages = req.messages
        let stream = EventStream<ChatDelta, AssistantMessage>()
        let msg = AssistantMessage(ContentList.ofText("ok"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0)
        stream.emit(ChatDelta("", "", Some(msg.stopReason)))
        stream.setResult(msg)
        stream
    }
}

func pairingTestRuntime(provider: Provider, store: SessionStore): AgentRuntime {
    let cfg = AgentConfig.default()
    return testRuntime(cfg, provider, ToolRegistry(), store, TrustManager(),
        SkillRegistry(), AgentRegistry(), ProviderRegistry(), McpManager())
}

// 孤儿结果：只从请求里剔除，交还给宿主的历史原样保留
@Test
func request_orphanToolResultDroppedFromRequestOnly() {
    let provider = CapturingProvider()
    let store = MemorySessionStore()
    let runtime = pairingTestRuntime(provider, store)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("跑个命令"), 0))
    // 没有对应的 assistant tool_calls —— 历史被改写过才会出现
    msgs.add(ToolResultMessage("c1", "bash", ContentList.ofText("命令输出"), false, 0))
    msgs.add(UserMessage(ContentList.ofText("继续"), 0))
    let result = runtime.chat(msgs).result()

    var orphanInRequest = false
    for (m in provider.lastMessages) {
        match (m) {
            case _: ToolResultMessage => orphanInRequest = true
            case _ => ()
        }
    }
    @Expect(orphanInRequest, false)
    // 历史里那条工具输出仍在：运行时不为请求整形删宿主的数据
    var keptInHistory = false
    for (m in result) {
        match (m) {
            case tr: ToolResultMessage =>
                if (tr.toolCallId == "c1") { keptInHistory = true }
            case _ => ()
        }
    }
    @Expect(keptInHistory, true)
}

// 请求整体满足不变式：任何工具结果都紧跟认领它的 assistant
@Test
func request_toolPairingInvariantHolds() {
    let provider = CapturingProvider()
    let store = MemorySessionStore()
    let runtime = pairingTestRuntime(provider, store)
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("跑个命令"), 0))
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.ToolCall(ToolCallBlock("c1", "bash", JsonValue.Map(HashMap<String, JsonValue>()))))
    msgs.add(AssistantMessage(ContentList(blocks), "m", "fake", StopReason.ToolUse, TokenUsage(0, 0), 0))
    msgs.add(ToolResultMessage("c1", "bash", ContentList.ofText("输出"), false, 0))
    msgs.add(UserMessage(ContentList.ofText("继续"), 0))
    runtime.chat(msgs).result()

    let check = ArrayList<Message>(provider.lastMessages)
    @Expect(dropOrphanToolResults(check), 0)
    @Expect(ensureToolCallResults(check), 0)
}
