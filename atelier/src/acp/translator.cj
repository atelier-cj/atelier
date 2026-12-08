package atelier.acp

import std.collection.*
import acp.types.*
import atelier.agent.*
import atelier.message.AssistantMessage
// ACP 侧也有 ContentBlock，取别名避免歧义
import atelier.message.ContentBlock as MsgContentBlock

// 把 atelier 运行时事件翻译为 ACP session/update 通知。
// per-ACP-session 单实例：内部维护回合计数与「当前 assistant 文本消息」的 messageId，
// 保证同一回合的增量 chunk 共用同一 messageId（ACP v1 message id 语义）。
public class AcpTranslator {
    private var turnNo: Int64 = 0
    private var openMessageId: ?String = None
    // 本轮 run 是否已经推送过失败说明（TurnEndEvent 推过，AgentEndEvent 就不再重复）
    private var failurePushed: Bool = false

    public init() {}

    // 会话生命周期（load/resume）后如需从新回合开始，调用本方法
    public func reset(): Unit {
        this.turnNo = 0
        this.openMessageId = None
        this.failurePushed = false
    }

    // 处理单个事件，返回 0..N 条 session/update（按协议顺序组织）
    public func translate(ev: AgentEvent): ArrayList<SessionUpdate> {
        let out = ArrayList<SessionUpdate>()
        match (ev) {
            case _: AgentStartEvent => this.failurePushed = false
            case _: MessageStartEvent => ()
            case _: TurnStartEvent =>
                // 新回合：先前回合的文本消息闭合
                this.turnNo++
                this.openMessageId = None
            case te: TurnEndEvent =>
                // 失败回合：文本增量可能一条都没发过，宿主只能拿到一个错误响应、不知道原因。
                // 判据是 `reason`（回合事实），不是 `stopReason`（模型这条回复的字段）——
                // 后者表达不了「预算耗尽 / 钩子短路 / 回合上限」这类同属失败的收尾。
                // 正常回合不重复推送已发过的增量。
                match (te.message) {
                    case am: AssistantMessage =>
                        if (isFailedReason(te.reason)) {
                            let sb = StringBuilder()
                            for (b in am.content.blocks()) {
                                match (b) {
                                    case MsgContentBlock.TextBlock(txt) => sb.append(txt)
                                    case _ => ()
                                }
                            }
                            let text = sb.toString()
                            if (text != "") {
                                out.add(SessionUpdate.agentMessage(text, messageId: Some(this.currentMessageId())))
                                this.failurePushed = true
                            }
                        }
                    case _ => ()
                }
            case ae: AgentEndEvent =>
                // 崩溃收尾：运行时 catch 住异常直接结束，**没有 TurnEndEvent**，说明只写在
                // 消息列表末条（"[Runtime error: …]"）。不推的话宿主只看到一次错误响应，
                // 原因全靠猜；协议对端也不该为了看原因去翻服务端日志。
                if (isFailedReason(ae.reason) && !this.failurePushed) {
                    let text = lastNonEmptyText(ae.messages)
                    if (text != "") {
                        out.add(SessionUpdate.agentMessage(text, messageId: Some(this.currentMessageId())))
                        this.failurePushed = true
                    }
                }
            case _: CompactionEvent => ()
            case u: MessageUpdateEvent =>
                if (u.delta != "") {
                    out.add(SessionUpdate.agentMessage(u.delta, messageId: Some(this.currentMessageId())))
                }
            case e: MessageEndEvent =>
                // 文本增量已逐条发送；此处处理消息携带的工具调用声明
                match (e.message) {
                    case am: AssistantMessage =>
                        let calls = am.toolCalls()
                        for (tc in calls) {
                            out.add(SessionUpdate.toolCall(tc.id, tc.name,
                                kind: Some(toolKindFor(tc.name)),
                                status: Some(ToolStatusPending),
                                rawInput: Some(tc.args)))
                        }
                    case _ => ()
                }
                this.openMessageId = None
            case e: ToolExecutionStartEvent =>
                out.add(SessionUpdate.toolCallUpdate(e.toolCallId, status: Some(ToolStatusInProgress)))
            case e: ToolExecutionUpdateEvent =>
                if (e.progress != "") {
                    let c = ArrayList<ToolCallContent>()
                    c.add(ToolCallContent.ofContent(ContentBlock.ofText(e.progress)))
                    out.add(SessionUpdate.toolCallUpdate(e.toolCallId, content: Some(c)))
                }
            case e: ToolExecutionEndEvent =>
                let c = ArrayList<ToolCallContent>()
                c.add(ToolCallContent.ofContent(ContentBlock.ofText(e.result)))
                out.add(SessionUpdate.toolCallUpdate(e.toolCallId,
                    status: Some(if (e.isError) { ToolStatusFailed } else { ToolStatusCompleted }),
                    content: Some(c)))
            case _ => ()
        }
        out
    }

    // 当前回合 assistant 文本消息 id（首个增量时惰性分配）
    private func currentMessageId(): String {
        match (this.openMessageId) {
            case Some(id) => id
            case None =>
                let id = "msg_t" + this.turnNo.toString()
                this.openMessageId = Some(id)
                id
        }
    }
}

// 工具名 → ACP tool_call kind（启发式；未知归 other）
public func toolKindFor(toolName: String): String {
    let n = toolName
    if (n.contains("read")) { ToolKindRead }
    else if (n.contains("write")) { ToolKindEdit }
    else if (n.contains("edit")) { ToolKindEdit }
    else if (n.contains("bash") || n.contains("exec") || n.contains("run") || n.contains("shell")) { ToolKindExecute }
    else if (n.contains("grep") || n.contains("glob") || n.contains("search")) { ToolKindSearch }
    else if (n.contains("fetch")) { ToolKindFetch }
    else if (n.contains("delete") || n.contains("remove")) { ToolKindDelete }
    else if (n.contains("move") || n.contains("rename")) { ToolKindMove }
    else if (n.contains("think")) { ToolKindThink }
    else { ToolKindOther }
}
