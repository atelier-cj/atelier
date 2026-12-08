package atelier.acp

import std.collection.*
import acp.SessionRecord

// session/list 的分页与元数据：cwd 过滤、updatedAt 排序、keyset 游标、title/updatedAt 回填。

func listRecord(id: String, cwd: String, updated: String): SessionRecord {
    let r = SessionRecord(id, cwd, "backend_" + id)
    r.createdAt = updated
    r.updatedAt = updated
    r
}

func listRecords(): ArrayList<SessionRecord> {
    let records = ArrayList<SessionRecord>()
    records.add(listRecord("sess_a", "/work/alpha", "2026-12-08T10:00:01Z"))
    records.add(listRecord("sess_b", "/work/beta", "2026-12-08T10:00:02Z"))
    records.add(listRecord("sess_c", "/work/alpha", "2026-12-08T10:00:03Z"))
    records
}

// cwd 精确匹配：只返回该工作目录下的会话（TCK ACP-LIST-002 的语义）
@Test
func sessionList_cwdFilterKeepsMatchingOnly() {
    let (infos, next) = pageSessionInfos(listRecords(), Some("/work/alpha"), None, SessionPageSize)
    @Expect(infos.size, 2)
    @Expect(next.isNone(), true)
    for (i in infos) { @Expect(i.cwd, "/work/alpha") }
}

@Test
func sessionList_cwdFilterUnmatchedReturnsEmpty() {
    let (infos, _) = pageSessionInfos(listRecords(), Some("/work/no-such-dir"), None, SessionPageSize)
    @Expect(infos.size, 0)
}

// cwd 是精确匹配而非前缀：/work 不命中 /work/alpha
@Test
func sessionList_cwdFilterIsExactNotPrefix() {
    let (infos, _) = pageSessionInfos(listRecords(), Some("/work"), None, SessionPageSize)
    @Expect(infos.size, 0)
}

// 第一页必须是最新的会话：按 updatedAt 倒序
@Test
func sessionList_newestFirst() {
    let (infos, _) = pageSessionInfos(listRecords(), None, None, SessionPageSize)
    @Expect(infos.size, 3)
    @Expect(infos[0].sessionId, "sess_c")
    @Expect(infos[1].sessionId, "sess_b")
    @Expect(infos[2].sessionId, "sess_a")
}

// 旧映射没有 updatedAt：回退 createdAt 排序，不能因为缺字段掉到最后
@Test
func sessionList_fallsBackToCreatedAt() {
    let records = ArrayList<SessionRecord>()
    let old = SessionRecord("sess_old", "/w", "b1")
    old.createdAt = "2026-12-08T11:00:00Z"   // updatedAt 留空
    let fresh = listRecord("sess_new", "/w", "2026-12-08T10:00:00Z")
    records.add(fresh)
    records.add(old)
    let (infos, _) = pageSessionInfos(records, None, None, SessionPageSize)
    @Expect(infos[0].sessionId, "sess_old")
    @Expect(infos[0].updatedAt, Some("2026-12-08T11:00:00Z"))
}

// title 写进协议对象（映射记录里本来就有，只是以前没往下传）
@Test
func sessionList_carriesTitle() {
    let records = ArrayList<SessionRecord>()
    let r = listRecord("sess_t", "/w", "2026-12-08T10:00:00Z")
    r.title = Some("修 ACP 的 400")
    records.add(r)
    let (infos, _) = pageSessionInfos(records, None, None, SessionPageSize)
    @Expect(infos[0].title, Some("修 ACP 的 400"))
    @Expect(infos[0].updatedAt, Some("2026-12-08T10:00:00Z"))
}

// keyset 分页：三页拼起来 = 全量，且不重不漏
@Test
func sessionList_pagesByKeySet() {
    let records = ArrayList<SessionRecord>()
    var i = 0
    while (i < 5) {
        records.add(listRecord("sess_" + i.toString(), "/w", "2026-12-08T10:00:0" + i.toString() + "Z"))
        i++
    }
    let (page1, next1) = pageSessionInfos(records, None, None, 2)
    @Expect(page1.size, 2)
    @Expect(page1[0].sessionId, "sess_4")
    @Expect(page1[1].sessionId, "sess_3")
    @Expect(next1.isSome(), true)

    let after1 = decodeSessionCursor(next1.getOrThrow()).getOrThrow()
    let (page2, next2) = pageSessionInfos(records, None, Some(after1), 2)
    @Expect(page2.size, 2)
    @Expect(page2[0].sessionId, "sess_2")
    @Expect(page2[1].sessionId, "sess_1")
    @Expect(next2.isSome(), true)

    let after2 = decodeSessionCursor(next2.getOrThrow()).getOrThrow()
    let (page3, next3) = pageSessionInfos(records, None, Some(after2), 2)
    @Expect(page3.size, 1)
    @Expect(page3[0].sessionId, "sess_0")
    @Expect(next3.isNone(), true)
}

// 游标形状不对 → 拒绝（调用方把它翻成 -32602，ACP-LIST-003）
@Test
func sessionList_rejectsMalformedCursor() {
    @Expect(decodeSessionCursor("_tck-never-issued-cursor").isNone(), true)
    @Expect(decodeSessionCursor("").isNone(), true)
    @Expect(decodeSessionCursor("|sess_a").isNone(), true)
    @Expect(decodeSessionCursor("2026-12-08T10:00:00Z|").isNone(), true)

    // 合法形状照常解析
    match (decodeSessionCursor("2026-12-08T10:00:00Z|sess_a")) {
        case Some(v) =>
            let (key, sid) = v
            @Expect(key, "2026-12-08T10:00:00Z")
            @Expect(sid, "sess_a")
        case None => @Fail("well-formed cursor must decode")
    }
}

// 会话标题取自首条用户消息：只取第一行，按码点截断（不能按字节切）
@Test
func sessionTitle_firstLineAndRuneTruncation() {
    @Expect(sessionTitleOf("  修 ACP 的 400\n第二行不要"), Some("修 ACP 的 400"))
    @Expect(sessionTitleOf("   \n  ").isNone(), true)

    var long = ""
    var i = 0
    while (i < 80) {
        long += "汉"
        i++
    }
    match (sessionTitleOf(long)) {
        case Some(t) =>
            // 60 个码点 + 省略号，且没有切坏多字节字符
            @Expect(Int64(t.toRuneArray().size), Int64(61))
            @Expect(t.toRuneArray()[60].toString(), "…")
        case None => @Fail("long title must be truncated, not dropped")
    }
}
