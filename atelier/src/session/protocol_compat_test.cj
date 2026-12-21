package atelier.session

import atelier.message.*
import atelier.util.toJsonString
import std.collection.*
import jsonvalue.*

func mapOf(pairs: Array<(String, JsonValue)>): JsonValue {
    let m = HashMap<String, JsonValue>()
    for ((k, v) in pairs) { m[k] = v }
    JsonValue.Map(m)
}

// 新协议消息/内容块经会话 JSON 落盘后必须完整回来：
// SystemMessage（含 tool_addition）、ToolSearch*、ImageFile* 与 tool_reference。
@Test
func session_protocolMessagesRoundtrip() {
    let entries = ArrayList<Entry>()

    let userBlocks = ArrayList<ContentBlock>()
    userBlocks.add(ContentBlock.TextBlock("看图"))
    userBlocks.add(ContentBlock.ImageBlock("YWJj", "image/png"))
    userBlocks.add(ContentBlock.ImageBlock("YWJjMg==", "image/png", "high"))
    userBlocks.add(ContentBlock.ImageFileBlock("file-api-1"))
    userBlocks.add(ContentBlock.ImageFileDataBlock("data:image/png;base64,xyz", "a.png"))
    entries.add(Entry("e1", None, 1, UserMessage(ContentList(userBlocks), 1)))

    let systemBlocks = ArrayList<ContentBlock>()
    systemBlocks.add(ContentBlock.TextBlock("系统更新"))
    systemBlocks.add(ContentBlock.ToolAdditionBlock("get_weather"))
    entries.add(Entry("e2", Some("e1"), 2, SystemMessage(ContentList(systemBlocks), 2)))

    let toolBlocks = ArrayList<ContentBlock>()
    toolBlocks.add(ContentBlock.TextBlock("已加载"))
    toolBlocks.add(ContentBlock.ToolReferenceBlock("get_weather"))
    entries.add(Entry("e3", Some("e2"), 3,
        ToolResultMessage("call_1", "search", ContentList(toolBlocks), false, 3)))

    let args = mapOf([("query", JsonValue.String("weather"))])
    entries.add(Entry("e4", Some("e3"), 4,
        ToolSearchCallMessage("call_2", "client", args, id: "ts_1", status: "completed", timestamp: 4)))

    let toolDefs = ArrayList<JsonValue>()
    toolDefs.add(mapOf([("type", JsonValue.String("function")),
        ("name", JsonValue.String("get_weather"))]))
    entries.add(Entry("e5", Some("e4"), 5,
        ToolSearchOutputMessage("call_2", "client", toolDefs, timestamp: 5)))

    let back = entriesFromJson(entriesToJson(entries))
    @Expect(back.size, 5)

    // UserMessage：文本 + 四种图片形态都要在
    match (back[0].message) {
        case um: UserMessage =>
            @Expect(textOfMsg(um), "看图")
            var images = Int64(0)
            var sawFileRef = false
            var sawFileData = false
            var sawDetail = false
            for (b in um.content.blocks()) {
                if (isImageBlock(b)) { images++ }
                match (b) {
                    case ContentBlock.ImageFileBlock(id) => sawFileRef = (id == "file-api-1")
                    case ContentBlock.ImageFileDataBlock(data, filename) =>
                        sawFileData = data.startsWith("data:image/png") && filename == "a.png"
                    case ContentBlock.ImageBlock(_, _, detail) => sawDetail = (detail == "high")
                    case _ => ()
                }
            }
            @Expect(images, 4)
            @Expect(sawFileRef, true)
            @Expect(sawFileData, true)
            @Expect(sawDetail, true)
        case _ => @Fail("user message type lost")
    }

    // SystemMessage：文本与 tool_addition 都保留
    match (back[1].message) {
        case sm: SystemMessage =>
            @Expect(textOfMsg(sm), "系统更新")
            let adds = toolAdditionsOf(sm.content)
            @Expect(adds.size, 1)
            @Expect(adds[0], "get_weather")
        case _ => @Fail("system message type lost")
    }

    // ToolResultMessage：tool_reference 保留
    match (back[2].message) {
        case tm: ToolResultMessage =>
            let refs = toolReferencesOf(tm.content)
            @Expect(refs.size, 1)
            @Expect(refs[0], "get_weather")
        case _ => @Fail("tool result message type lost")
    }

    // ToolSearchCallMessage：参数、id、status 保留
    match (back[3].message) {
        case tsc: ToolSearchCallMessage =>
            @Expect(tsc.callId, "call_2")
            @Expect(tsc.execution, "client")
            @Expect(tsc.id, "ts_1")
            @Expect(tsc.status, "completed")
            @Expect(toJsonString(tsc.arguments), "{\"query\":\"weather\"}")
        case _ => @Fail("tool_search_call message type lost")
    }

    // ToolSearchOutputMessage：工具定义数组保留
    match (back[4].message) {
        case tso: ToolSearchOutputMessage =>
            @Expect(tso.callId, "call_2")
            @Expect(tso.execution, "client")
            @Expect(tso.tools.size, 1)
        case _ => @Fail("tool_search_output message type lost")
    }
}

// 同一性判定：新增消息类型不能永远落到 false，否则 extractNewMessages 会把旧消息当新消息重复落库。
@Test
func session_sameMessage_newProtocolMessages() {
    let a = SystemMessage(ContentList(ArrayList<ContentBlock>([
        ContentBlock.TextBlock("update"),
        ContentBlock.ToolAdditionBlock("t1")
    ])), 1)
    let b = SystemMessage(ContentList(ArrayList<ContentBlock>([
        ContentBlock.TextBlock("update"),
        ContentBlock.ToolAdditionBlock("t1")
    ])), 2)
    let c = SystemMessage(ContentList(ArrayList<ContentBlock>([
        ContentBlock.TextBlock("update"),
        ContentBlock.ToolAdditionBlock("t2")
    ])), 2)
    @Expect(sameMessage(a, b), true)
    @Expect(sameMessage(a, c), false)

    let args1 = mapOf([("query", JsonValue.String("a"))])
    let args2 = mapOf([("query", JsonValue.String("b"))])
    let tsc1 = ToolSearchCallMessage("call_1", "client", args1, timestamp: 1)
    let tsc2 = ToolSearchCallMessage("call_1", "client", args1, timestamp: 9)
    let tsc3 = ToolSearchCallMessage("call_1", "client", args2, timestamp: 2)
    @Expect(sameMessage(tsc1, tsc2), true)
    @Expect(sameMessage(tsc1, tsc3), false)

    let defs = ArrayList<JsonValue>()
    defs.add(mapOf([("type", JsonValue.String("function")),
        ("name", JsonValue.String("t1"))]))
    let tso1 = ToolSearchOutputMessage("call_1", "client", defs, timestamp: 1)
    let tso2 = ToolSearchOutputMessage("call_1", "client", defs, timestamp: 9)
    @Expect(sameMessage(tso1, tso2), true)
}
