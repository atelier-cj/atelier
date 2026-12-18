package cli

import std.collection.*
import std.io.OutputStream
import std.sync.*
import cjterm_stream.*
import atelier.message.*
import atelier.agent.*
import atelier.provider.*
import atelier.session.*
import atelier.tool.*
import atelier.trust.*
import atelier.skill.*
import atelier.event.EventStream
import ystyle::xisp_terminal.*

// ═══════ 流式正文与最终帧 ═════════════════════════════════════
// TUI 不能只把事件当「有动静」的滴答：MessageUpdateEvent 带的是实时累积正文，
// 不渲染它，生成期间界面就只剩「生成中…」，和卡死长得一样。

/** 收集写到终端的原始字节（按 UTF-8 解码），用于断言真正上屏的帧内容。 */
class CaptureStream <: OutputStream {
    private var sb = StringBuilder()
    private let lock = Mutex()

    public func write(buffer: Array<Byte>): Unit {
        let s = String.fromUtf8(buffer)
        synchronized(this.lock) { this.sb.append(s) }
    }

    public func flush(): Unit {}

    public func text(): String {
        synchronized(this.lock) { this.sb.toString() }
    }
}

func waitForCapture(cap: CaptureStream, needle: String): Bool {
    var guard = 0
    while (guard < 300) {
        if (cap.text().contains(needle)) { return true }
        sleep(Duration.millisecond * 20)
        guard = guard + 1
    }
    false
}

func countLinesContaining(lines: ArrayList<String>, needle: String): Int64 {
    var n: Int64 = 0
    for (l in lines) {
        if (l.contains(needle)) { n = n + 1 }
    }
    n
}

/** 先流出一段正文并卡在闸门上，放行后再补齐并收尾。 */
class GatedStreamingProvider <: Provider {
    private let gate: AtomicBool

    init(gate: AtomicBool) { this.gate = gate }

    public func name(): String { "gated-streaming" }

    public func chat(req: ChatRequest): ChatResponse {
        ChatResponse(AssistantMessage(ContentList.ofText("流式正文补齐"), "", "",
            StopReason.EndTurn, TokenUsage(0, 0), 0))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            stream.emit(ChatDelta("流式正文", "", None))
            var waited: Int64 = 0
            while (!this.gate.load() && waited < 4000) {
                sleep(Duration.millisecond * 10)
                waited = waited + 10
            }
            let msg = AssistantMessage(ContentList.ofText("流式正文补齐"), "", "",
                StopReason.EndTurn, TokenUsage(0, 0), 0)
            stream.emit(ChatDelta("补齐", "", Some(StopReason.EndTurn)))
            stream.setResult(msg)
            stream.close()
        }
        stream
    }
}

@Test
func chatTui_streamsPartialTextAndFinalFrame() {
    let gate = AtomicBool(false)
    let cap = CaptureStream()
    let store = MemorySessionStore()
    let trustMgr = TrustManager()
    let tui = ChatTui("default", SlashCommandRegistry(trustMgr), AgentConfig.default(),
        cliTestSpec(ToolRegistry(), store, trustMgr, SkillRegistry(), AgentRegistry(),
            ProviderRegistry(), McpManager(), GatedStreamingProvider(gate)),
        "sess_test_streaming", "/tmp/atelier-tui-test")
    tui.out = AutoStream.alwaysAnsi(cap)
    let fake = FakeTerminal(ArrayList<KeyEvent>())

    tui.input = toRunes("问")
    tui.submit(fake)
    // 生成中：半截正文必须既进消息区，也真正写到了终端
    @Assert(waitForLine(tui, "流式正文", 80))
    @Assert(waitForCapture(cap, "流式正文"))

    // 收尾：完整回复上屏，半截块消失（消息区只留一条最终回复）
    gate.store(true)
    waitTurn(tui)
    @Assert(waitForCapture(cap, "流式正文补齐"))
    let lines = tui.messageLines(80)
    @Assert(hasLine(lines, "流式正文补齐"))
    @Expect(countLinesContaining(lines, "流式正文"), 1)
    // 最终回复与用户输入都落库
    let stored = store.load("sess_test_streaming")
    @Expect(stored.size, 2)
    match (stored[1]) {
        case am: AssistantMessage => @Expect(contentText(am.content), "流式正文补齐")
        case _ => @Fail("expected assistant reply last")
    }
}

// ═══════ 多轮落库 ═══════════════════════════════════════════════
// 第一轮之后的每一轮都必须带上用户提问：拿提交后（已含用户消息）的旧表
// 与最终表求差集，只会剩下助手消息，重新加载会话时用户那几行会消失。

@Test
func chatTui_multiTurnPersistsEachUserAndAssistant() {
    let store = MemorySessionStore()
    let trustMgr = TrustManager()
    let tui = ChatTui("default", SlashCommandRegistry(trustMgr), AgentConfig.default(),
        cliTestSpec(ToolRegistry(), store, trustMgr, SkillRegistry(), AgentRegistry(),
            ProviderRegistry(), McpManager(), StubProvider()),
        "sess_test_multiturn", "/tmp/atelier-tui-test")
    let fake = FakeTerminal(ArrayList<KeyEvent>())

    submitText(tui, fake, "第一问")
    submitText(tui, fake, "第二问")
    let msgs = store.load("sess_test_multiturn")
    @Expect(msgs.size, 4)
    match (msgs[0]) {
        case um: UserMessage => @Expect(contentText(um.content), "第一问")
        case _ => @Fail("expected first user message")
    }
    match (msgs[1]) {
        case am: AssistantMessage => @Expect(contentText(am.content), "ok")
        case _ => @Fail("expected first assistant message")
    }
    match (msgs[2]) {
        case um: UserMessage => @Expect(contentText(um.content), "第二问")
        case _ => @Fail("expected second user message")
    }
    match (msgs[3]) {
        case am: AssistantMessage => @Expect(contentText(am.content), "ok")
        case _ => @Fail("expected second assistant message")
    }
}
