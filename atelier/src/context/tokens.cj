package atelier.context

import atelier.message.*
import atelier.util.toJsonString
import std.collection.*

// 未知图片的保守估算上限：不把图片当文本漏算，也不依赖具体视觉模型的网格参数。
// 宿主知道自己模型的准确口径时可以自行做更精细的估算（本函数只保底）。
const IMAGE_TOKEN_ESTIMATE: Int64 = 1024

public func estimateTokens(messages: ArrayList<Message>): Int64 {
    var total: Int64 = 0
    for (m in messages) { total += estimateMessageTokens(m) }
    total
}

public func estimateTextTokens(text: String): Int64 {
    Int64(text.size / 4)
}

func estimateContentTokens(cl: ContentList): Int64 {
    var t: Int64 = 0
    for (b in cl.blocks()) {
        match (b) {
            case ContentBlock.TextBlock(s) => t += estimateTextTokens(s)
            case ContentBlock.ToolCall(tc) =>
                t += estimateTextTokens(tc.name) + estimateTextTokens(toJsonString(tc.args)) + 10
            case ContentBlock.ToolResultBlock(_, r) => t += estimateTextTokens(r)
            case ContentBlock.ToolReferenceBlock(name) => t += estimateTextTokens(name) + 4
            case ContentBlock.ToolAdditionBlock(name) => t += estimateTextTokens(name) + 4
            case ContentBlock.ImageBlock(_, _) => t += IMAGE_TOKEN_ESTIMATE
            case ContentBlock.ImageBlock(_, _, _) => t += IMAGE_TOKEN_ESTIMATE
            case ContentBlock.ImageFileBlock(_) => t += IMAGE_TOKEN_ESTIMATE
            case ContentBlock.ImageFileDataBlock(_, _) => t += IMAGE_TOKEN_ESTIMATE
        }
    }
    t
}

func estimateMessageTokens(m: Message): Int64 {
    match (m) {
        case um: UserMessage => 5 + estimateContentTokens(um.content)
        case sm: SystemMessage => 5 + estimateContentTokens(sm.content)
        case am: AssistantMessage => 5 + estimateContentTokens(am.content)
        case tm: ToolResultMessage => 5 + estimateContentTokens(tm.content)
        case cm: CompactionMessage => estimateTextTokens(cm.summary) + 20
        case tsc: ToolSearchCallMessage =>
            estimateTextTokens(tsc.callId) + estimateTextTokens(tsc.execution) +
                estimateTextTokens(toJsonString(tsc.arguments)) + 20
        case tso: ToolSearchOutputMessage =>
            estimateTextTokens(tso.callId) + estimateTextTokens(tso.execution) +
                estimateTextTokens(toJsonString(tso.tools)) + 20
        case am: ArchiveMessage =>
            estimateTextTokens(am.summary) + 20
        case _ => 50
    }
}
