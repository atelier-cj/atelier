package atelier.message

import std.collection.*

// 从 ContentList 提取纯文本（TextBlock 拼接；工具调用/图片等块忽略）
public func textFromContent(cl: ContentList): String {
    var r = ""
    for (b in cl.blocks()) {
        match (b) { case ContentBlock.TextBlock(t) => r = r + t; case _ => () }
    }
    r
}

// 消息整体纯文本。
//
// 新增角色必须在这里明确表态：SystemMessage 是模型可见的 system 更新，文本不能丢；
// ToolSearch* 是协议控制消息（没有面向用户的正文），返回空串；Archive 是内部标记，
// 也不进入文本视图。
public func textOfMsg(m: Message): String {
    let cl = match (m) {
        case um: UserMessage => um.content
        case sm: SystemMessage => sm.content
        case am: AssistantMessage => am.content
        case tm: ToolResultMessage => tm.content
        case cm: CompactionMessage => ContentList.ofText(cm.summary)
        case _: ToolSearchCallMessage => ContentList.ofText("")
        case _: ToolSearchOutputMessage => ContentList.ofText("")
        case _: ArchiveMessage => ContentList.ofText("")
        case _ => ContentList.ofText("")
    }
    textFromContent(cl)
}

// 消息类型名：用于日志/错误定位（协议策略检查报错要能说清是哪类消息）
public func messageTypeName(m: Message): String {
    match (m) {
        case _: UserMessage => "UserMessage"
        case _: SystemMessage => "SystemMessage"
        case _: AssistantMessage => "AssistantMessage"
        case _: ToolResultMessage => "ToolResultMessage"
        case _: ToolSearchCallMessage => "ToolSearchCallMessage"
        case _: ToolSearchOutputMessage => "ToolSearchOutputMessage"
        case _: CompactionMessage => "CompactionMessage"
        case _: ArchiveMessage => "ArchiveMessage"
        case _ => "UnknownMessage"
    }
}

// 内容块类型名：协议策略检查/诊断信息用
public func contentBlockTypeName(b: ContentBlock): String {
    match (b) {
        case ContentBlock.TextBlock(_) => "TextBlock"
        case ContentBlock.ToolCall(_) => "ToolCall"
        case ContentBlock.ToolResultBlock(_, _) => "ToolResultBlock"
        case ContentBlock.ToolReferenceBlock(_) => "ToolReferenceBlock"
        case ContentBlock.ToolAdditionBlock(_) => "ToolAdditionBlock"
        case ContentBlock.ImageBlock(_, _) => "ImageBlock"
        case ContentBlock.ImageBlock(_, _, _) => "ImageBlock"
        case ContentBlock.ImageFileBlock(_) => "ImageFileBlock"
        case ContentBlock.ImageFileDataBlock(_, _) => "ImageFileDataBlock"
    }
}

// 延迟工具激活声明（SystemMessage 里的 ToolAdditionBlock）
public func toolAdditionsOf(cl: ContentList): ArrayList<String> {
    let out = ArrayList<String>()
    for (b in cl.blocks()) {
        match (b) {
            case ContentBlock.ToolAdditionBlock(name) => out.add(name)
            case _ => ()
        }
    }
    out
}

// 工具结果里的 tool_reference 声明
public func toolReferencesOf(cl: ContentList): ArrayList<String> {
    let out = ArrayList<String>()
    for (b in cl.blocks()) {
        match (b) {
            case ContentBlock.ToolReferenceBlock(name) => out.add(name)
            case _ => ()
        }
    }
    out
}
