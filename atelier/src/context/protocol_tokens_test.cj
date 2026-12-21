package atelier.context

import atelier.message.*
import std.collection.*
import jsonvalue.*

@Test
func estimateTokens_systemMessageCountsText() {
    let text = "这是一段足够长的系统更新内容，用来确认估算没有把它当成默认的固定值。"
    let msg: Message = SystemMessage(ContentList.ofText(text), 0)
    let tokens = estimateTokens(ArrayList<Message>([msg]))
    @Expect(tokens > 5, true)
    @Expect(tokens > estimateTextTokens(text), true)
}

@Test
func estimateTokens_imageBlocksAreNotFree() {
    let forms = ArrayList<ContentBlock>()
    forms.add(ContentBlock.ImageBlock("YWJj", "image/png"))
    forms.add(ContentBlock.ImageBlock("YWJj", "image/png", "high"))
    forms.add(ContentBlock.ImageFileBlock("file-api-1"))
    forms.add(ContentBlock.ImageFileDataBlock("data:image/png;base64,xyz", "a.png"))
    for (b in forms) {
        let msg: Message = UserMessage(ContentList(ArrayList<ContentBlock>([b])), 0)
        let tokens = estimateTokens(ArrayList<Message>([msg]))
        // 每张图片按保守上限计，不能落到 10 这种"按文本漏算"的档位
        @Expect(tokens >= 1024, true)
    }
}

@Test
func estimateTokens_toolProtocolMessagesAreCounted() {
    let args = HashMap<String, JsonValue>()
    args["query"] = JsonValue.String("weather")
    let call: Message = ToolSearchCallMessage("call_1", "client", JsonValue.Map(args), timestamp: 0)

    let defs = ArrayList<JsonValue>()
    let defMap = HashMap<String, JsonValue>()
    defMap["name"] = JsonValue.String("get_weather")
    defs.add(JsonValue.Map(defMap))
    let output: Message = ToolSearchOutputMessage("call_1", "client", defs, timestamp: 0)

    let systemBlocks = ArrayList<ContentBlock>()
    systemBlocks.add(ContentBlock.TextBlock("update"))
    systemBlocks.add(ContentBlock.ToolAdditionBlock("get_weather"))
    let sys: Message = SystemMessage(ContentList(systemBlocks), 0)

    let toolBlocks = ArrayList<ContentBlock>()
    toolBlocks.add(ContentBlock.TextBlock("ok"))
    toolBlocks.add(ContentBlock.ToolReferenceBlock("get_weather"))
    let tr: Message = ToolResultMessage("call_1", "search", ContentList(toolBlocks), false, 0)

    let archive: Message = ArchiveMessage(0, 3, "一段归档摘要", 0)

    @Expect(estimateTokens(ArrayList<Message>([call])) >= 20, true)
    @Expect(estimateTokens(ArrayList<Message>([output])) >= 20, true)
    @Expect(estimateTokens(ArrayList<Message>([sys])) > 5, true)
    @Expect(estimateTokens(ArrayList<Message>([tr])) > 5, true)
    @Expect(estimateTokens(ArrayList<Message>([archive])) >= 20, true)
}
