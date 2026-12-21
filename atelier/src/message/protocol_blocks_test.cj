package atelier.message

import std.collection.*
import jsonvalue.*

// 新消息/内容块清单：任何新角色或新块都必须在这里与 messageTypeName/contentBlockTypeName
// 的穷举匹配中表态。contentBlockTypeName 没有通配分支，llm_api 再增块时会直接编译失败。
@Test
func message_allKnownRolesClassified() {
    let msgs = ArrayList<Message>()
    msgs.add(UserMessage(ContentList.ofText("u"), 0))
    msgs.add(SystemMessage(ContentList.ofText("s"), 0))
    msgs.add(AssistantMessage(ContentList.ofText("a"), "", "", StopReason.EndTurn, TokenUsage(0, 0), 0))
    msgs.add(ToolResultMessage("c1", "t", ContentList.ofText("r"), false, 0))
    msgs.add(ToolSearchCallMessage("c2", "client", JsonValue.Map(HashMap<String, JsonValue>())))
    msgs.add(ToolSearchOutputMessage("c2", "client", ArrayList<JsonValue>()))
    msgs.add(CompactionMessage("summary", 10, 0))
    msgs.add(ArchiveMessage(0, 2, "archived", 0))
    for (m in msgs) {
        @Expect(messageTypeName(m) != "UnknownMessage", true)
    }
}

@Test
func contentBlock_allKnownKindsClassified() {
    let blocks = ArrayList<ContentBlock>()
    blocks.add(ContentBlock.TextBlock("t"))
    blocks.add(ContentBlock.ToolCall(ToolCallBlock("c1", "t", JsonValue.Map(HashMap<String, JsonValue>()))))
    blocks.add(ContentBlock.ToolResultBlock("c1", "r"))
    blocks.add(ContentBlock.ToolReferenceBlock("t"))
    blocks.add(ContentBlock.ToolAdditionBlock("t"))
    blocks.add(ContentBlock.ImageBlock("YWJj", "image/png"))
    blocks.add(ContentBlock.ImageBlock("YWJj", "image/png", "high"))
    blocks.add(ContentBlock.ImageFileBlock("file-1"))
    blocks.add(ContentBlock.ImageFileDataBlock("data:image/png;base64,YWJj", "a.png"))
    for (b in blocks) {
        @Expect(contentBlockTypeName(b) != "", true)
    }
}

@Test
func textOfMsg_systemIsVisible_toolSearchIsControl() {
    let sm = SystemMessage(ContentList.ofText("system update"), 0)
    @Expect(textOfMsg(sm), "system update")
    let tsc = ToolSearchCallMessage("c1", "client", JsonValue.Map(HashMap<String, JsonValue>()))
    @Expect(textOfMsg(tsc), "")
    let tso = ToolSearchOutputMessage("c1", "client", ArrayList<JsonValue>())
    @Expect(textOfMsg(tso), "")
}
