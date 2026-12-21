package atelier.agent

import atelier.message.*
import atelier.provider.*
import atelier.event.EventStream
import std.collection.*
import stdx.log.*

// ==================== 协议策略（默认 conservative） ====================
//
// atelier 自己只生成旧协议形状；llm_api 的 mid-system / deferred / tool_search 是可选扩展。
// 这里做两件事：
//   1. 生效能力 = 宿主显式开启 ∩ provider 自报（只能收窄，不能扩大）；
//   2. 发请求前检查历史与工具声明：不支持的形状明确失败，不静默丢内容。
//
// 检查放在 provider 包装层（而不是散落在各个调用点）：主循环、压缩摘要、子 agent 都经过
// 同一个 provider 入口，新增路径不会绕过这道关。

public func effectiveProtocolCapabilities(provider: Provider,
    host: ToolProtocolCapabilities, model: String): ToolProtocolCapabilities {
    let actual = provider.toolCapabilities(model)
    ToolProtocolCapabilities(
        midSystemMessages: host.midSystemMessages && actual.midSystemMessages,
        deferredTools: host.deferredTools && actual.deferredTools,
        toolReferences: host.toolReferences && actual.toolReferences,
        toolSearch: host.toolSearch && actual.toolSearch,
        reasoningReplay: host.reasoningReplay && actual.reasoningReplay
    )
}

// 检查一条请求是否含有当前生效能力不支持的协议形状。
// 返回 None 表示可以发；Some(msg) 是给调用方/用户看的明确错误（含下标与类型）。
public func protocolPolicyViolation(req: ChatRequest, caps: ToolProtocolCapabilities): Option<String> {
    var i: Int64 = 0
    for (m in req.messages) {
        match (m) {
            case sm: SystemMessage =>
                if (!caps.midSystemMessages) {
                    return Some("history[${i}] ${messageTypeName(sm)}: mid-conversation system messages are not enabled " +
                        "(requires host opt-in and provider capability midSystemMessages)")
                }
                var bi: Int64 = 0
                for (b in sm.content.blocks()) {
                    match (b) {
                        case ContentBlock.ToolAdditionBlock(name) =>
                            if (!caps.deferredTools) {
                                return Some("history[${i}] ${messageTypeName(sm)} block[${bi}] " +
                                    "ToolAdditionBlock('${name}'): deferred tool additions are not enabled " +
                                    "(requires deferredTools)")
                            }
                        case ContentBlock.ToolReferenceBlock(_) =>
                            return Some("history[${i}] ${messageTypeName(sm)} block[${bi}] " +
                                "ToolReferenceBlock: tool_reference is only allowed inside ToolResultMessage")
                        case _ => ()
                    }
                    bi++
                }
            case tm: ToolResultMessage =>
                var bi: Int64 = 0
                for (b in tm.content.blocks()) {
                    match (b) {
                        case ContentBlock.ToolReferenceBlock(name) =>
                            if (!caps.toolReferences) {
                                return Some("history[${i}] ${messageTypeName(tm)} block[${bi}] " +
                                    "ToolReferenceBlock('${name}'): tool_reference is not enabled " +
                                    "(requires toolReferences)")
                            }
                        case ContentBlock.ToolAdditionBlock(_) =>
                            return Some("history[${i}] ${messageTypeName(tm)} block[${bi}] " +
                                "ToolAdditionBlock: tool_addition is only allowed inside SystemMessage")
                        case _ => ()
                    }
                    bi++
                }
            case _: ToolSearchCallMessage =>
                if (!caps.toolSearch) {
                    return Some("history[${i}] ToolSearchCallMessage: tool_search is not enabled " +
                        "(requires toolSearch)")
                }
            case _: ToolSearchOutputMessage =>
                if (!caps.toolSearch) {
                    return Some("history[${i}] ToolSearchOutputMessage: tool_search is not enabled " +
                        "(requires toolSearch)")
                }
            case am: AssistantMessage =>
                for (b in am.content.blocks()) {
                    match (b) {
                        case ContentBlock.ToolCall(tc) =>
                            if (tc.name == "tool_search" && !caps.toolSearch) {
                                return Some("history[${i}] AssistantMessage: tool_search call is not enabled " +
                                    "(requires toolSearch)")
                            }
                        case _ => ()
                    }
                }
            case _ => ()
        }
        i++
    }
    var ti: Int64 = 0
    for (t in req.tools) {
        if (t.kind == "tool_search") {
            if (!caps.toolSearch) {
                return Some("tools[${ti}] '${t.name}': tool_search tool is not enabled (requires toolSearch)")
            }
        } else if (t.kind != "function") {
            return Some("tools[${ti}] '${t.name}': unsupported tool kind '${t.kind}' " +
                "(only 'function' and opt-in 'tool_search' are supported)")
        }
        if (t.deferLoading) {
            if (!caps.deferredTools) {
                return Some("tools[${ti}] '${t.name}': defer_loading is not enabled (requires deferredTools)")
            }
        }
        ti++
    }
    None
}

// 把中途 SystemMessage 的纯文本折入开头 system，返回 (改写后的请求, 折叠条数)。
// 只允许纯文本：含 tool_addition / 图片等块时降级会丢语义，明确失败而不是静默丢。
func downgradeMidSystemMessages(req: ChatRequest): (ChatRequest, Int64) {
    let kept = ArrayList<Message>()
    let extras = ArrayList<String>()
    var dropped: Int64 = 0
    var i: Int64 = 0
    for (m in req.messages) {
        match (m) {
            case sm: SystemMessage =>
                for (b in sm.content.blocks()) {
                    match (b) {
                        case ContentBlock.TextBlock(_) => ()
                        case other => throw Exception("protocol policy: cannot downgrade history[${i}] " +
                            "SystemMessage: contains ${contentBlockTypeName(other)} " +
                            "(only text blocks can be folded into the opening system prompt)")
                    }
                }
                let t = textFromContent(sm.content)
                if (t != "") { extras.add(t) }
                dropped++
            case _ => kept.add(m)
        }
        i++
    }
    if (dropped == 0) { return (req, 0) }
    var sys = req.systemPrompt
    for (t in extras) {
        if (sys != "") { sys += "\n\n" }
        sys += t
    }
    let rewritten = ChatRequest(req.model, kept, req.temperature, req.maxTokens,
        req.reasoningEffort, req.tools, req.extra, systemPrompt: sys)
    (rewritten, dropped)
}

/**
 * 协议策略闸门。
 *
 * 顺序：raw provider → ProtocolPolicyMiddleware → 宿主中间件（先注入者最外层）。
 * 即宿主中间件可以改写请求，最终仍由这道闸门按「改写后的请求」检查；能力取原始 provider
 * 的自报值（中间件包装器不负责转发 toolCapabilities）。
 */
public class ProtocolPolicyMiddleware <: ProviderMiddleware {
    private let hostCapabilities: ToolProtocolCapabilities
    private let downgradeMidSystem: Bool

    public init(hostCapabilities: ToolProtocolCapabilities, downgradeMidSystem!: Bool = false) {
        this.hostCapabilities = hostCapabilities
        this.downgradeMidSystem = downgradeMidSystem
    }

    public func wrap(provider: Provider): Provider {
        ProtocolPolicyWrapper(this, provider)
    }

    func apply(req: ChatRequest, inner: Provider): ChatRequest {
        let caps = effectiveProtocolCapabilities(inner, this.hostCapabilities, req.model)
        var effectiveReq = req
        if (!caps.midSystemMessages && this.downgradeMidSystem) {
            let (rewritten, count) = downgradeMidSystemMessages(effectiveReq)
            if (count > 0) {
                getGlobalLogger([("name", "ProtocolPolicy")]).warn(
                    "downgraded ${count} mid-conversation system message(s) into the opening system prompt " +
                        "(midSystemMessages is not available for model '${req.model}')", Array<Attr>())
                effectiveReq = rewritten
            }
        }
        match (protocolPolicyViolation(effectiveReq, caps)) {
            case Some(msg) => throw Exception("protocol policy: " + msg)
            case None => ()
        }
        effectiveReq
    }
}

class ProtocolPolicyWrapper <: Provider {
    private let outer: ProtocolPolicyMiddleware
    private let inner: Provider

    public init(outer: ProtocolPolicyMiddleware, inner: Provider) {
        this.outer = outer
        this.inner = inner
    }

    public func name(): String { this.inner.name() }

    public func chat(req: ChatRequest): ChatResponse {
        this.inner.chat(this.outer.apply(req, this.inner))
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.inner.chatStreaming(this.outer.apply(req, this.inner))
    }
}
