package atelier.acp

import std.collection.*
import atelier.message.*
import atelier.session.*

// session/load 重放前的读历史：必须区分「新会话没有历史」与「已存在的历史读失败」。
// 两者在存储上都抛异常，但前者正常、后者必须变成错误响应 —— 不然客户端看到的是
// 「加载成功、线程一片空白」。

class ReplayScriptedStore <: SessionStore {
    private let loadFails: Bool
    private let sessionExists: Bool
    public init(loadFails: Bool, sessionExists: Bool) {
        this.loadFails = loadFails
        this.sessionExists = sessionExists
    }
    public func save(id: String, header: SessionHeader, messages: ArrayList<Message>): Unit {}
    public func appendBranch(id: String, parentLeafId: String, messages: ArrayList<Message>): String { "" }
    public func load(id: String): ArrayList<Message> {
        if (this.loadFails) { throw Exception("corrupt entries") }
        let msgs = ArrayList<Message>()
        msgs.add(UserMessage(ContentList.ofText("旧消息"), 0))
        msgs
    }
    public func loadEntries(id: String): SessionData {
        SessionData(SessionHeader(1, id, 0, 0, "", "", "", None), ArrayList<Entry>())
    }
    public func list(): ArrayList<SessionHeader> { ArrayList<SessionHeader>() }
    public func delete(id: String): Unit {}
    public func fork(sourceId: String, leafId: String): SessionData {
        SessionData(SessionHeader(1, sourceId, 0, 0, "", "", "", None), ArrayList<Entry>())
    }
    public func exists(id: String): Bool { this.sessionExists }
}

@Test
func sessionLoad_okReturnsMessagesAndNoReason() {
    let (msgs, reason) = loadHistoryForReplay(ReplayScriptedStore(false, true), "s1")
    @Expect(msgs.size, 1)
    @Expect(reason.isNone(), true)
}

// 已存在却读不出来：必须给出原因（调用方据此回错误响应）
@Test
func sessionLoad_existingButUnreadableReportsReason() {
    let (msgs, reason) = loadHistoryForReplay(ReplayScriptedStore(true, true), "s1")
    @Expect(msgs.size, 0)
    match (reason) {
        case Some(msg) => @Expect(msg.contains("session history unavailable"), true)
        case None => @Fail("已存在的会话读失败必须上报，不能当成空历史")
    }
}

// 新会话（还没有落库）：读不到是正常的，不算失败
@Test
func sessionLoad_newSessionWithoutHistoryIsNotAnError() {
    let (msgs, reason) = loadHistoryForReplay(ReplayScriptedStore(true, false), "s1")
    @Expect(msgs.size, 0)
    @Expect(reason.isNone(), true)
}
