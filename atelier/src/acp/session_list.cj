package atelier.acp

import std.collection.*
import acp.SessionRecord
import acp.types.SessionInfo

// session/list 的三条协议语义（与 bridge 的回调解耦，便于单测）：
//
// 1) `cwd` 是**过滤条件**，不是提示：只返回工作目录与之一致的会话；没有匹配返回空数组。
// 2) `cursor` 是 **keyset 分页**：本实现签发的形状是 `<排序键>|<sessionId>`，
//    形状不对一律拒绝（-32602，ACP-LIST-003）；`nextCursor` 缺省 = 没有下一页。
// 3) 排序键 = `updatedAt`（旧映射没有时回退 `createdAt`），倒序；同值按 sessionId 倒序 ——
//    客户端拿到的第一页必须是最新的会话，翻页也不会因为底层 HashMap 顺序而抖动。

// 单页条数：协议没有 limit 字段，页大小由 Agent 定。
// 50 足够填满编辑器侧栏，又不至于让每次 list 都吐全量。
public let SessionPageSize: Int64 = 50

// 排序/游标用的键：优先最近活动时间，旧记录回退创建时间，两者都空则空串（排最后）
func sessionSortKey(r: SessionRecord): String {
    if (r.updatedAt != "") { return r.updatedAt }
    r.createdAt
}

// 倒序比较：a 是否排在 b 之前
func sessionBefore(a: SessionRecord, b: SessionRecord): Bool {
    let ka = sessionSortKey(a)
    let kb = sessionSortKey(b)
    if (ka != kb) { return ka > kb }
    a.sessionId > b.sessionId
}

// 排好序的副本（插入排序：会话数在数百量级，简单实现足够，也不依赖外部比较器）
func sortedSessions(records: ArrayList<SessionRecord>): ArrayList<SessionRecord> {
    let out = ArrayList<SessionRecord>()
    for (r in records) {
        var at = Int64(out.size)
        while (at > 0 && sessionBefore(r, out[at - 1])) { at-- }
        out.add(r, at: at)
    }
    out
}

// 游标 = "排序键|sessionId"（对客户端不透明；本端据此定位「严格排在它之后」的会话）
func encodeSessionCursor(r: SessionRecord): String {
    sessionSortKey(r) + "|" + r.sessionId
}

// 解析游标：形状不对 → None（调用方据此回 -32602）。
// 不校验「是不是我签发的」—— keyset 游标只是一条位置，形状非法才是客户端的错。
func decodeSessionCursor(cursor: String): Option<(String, String)> {
    match (cursor.indexOf("|")) {
        case Some(i) =>
            let key = cursor[0..i]
            let sid = cursor[(i + 1)..cursor.size]
            if (key == "" || sid == "") { return None }
            Some((key, sid))
        case None => None
    }
}

// 记录 → 协议对象：title / updatedAt 都是可选字段，有才填
func toSessionInfo(r: SessionRecord): SessionInfo {
    let info = SessionInfo()
    info.sessionId = r.sessionId
    info.cwd = r.cwd
    match (r.title) {
        case Some(t) => info.title = Some(t)
        case None => ()
    }
    let key = sessionSortKey(r)
    if (key != "") { info.updatedAt = Some(key) }
    info
}

// 过滤 → 排序 → keyset 切页。`after` 是已解析的游标（None = 第一页）。
// 返回（本页, nextCursor）；nextCursor 为 None 表示没有下一页。
func pageSessionInfos(records: ArrayList<SessionRecord>, cwd: ?String,
    after: ?(String, String), pageSize: Int64): (ArrayList<SessionInfo>, ?String) {
    let filtered = ArrayList<SessionRecord>()
    for (r in records) {
        match (cwd) {
            case Some(want) => if (r.cwd != want) { continue }
            case None => ()
        }
        filtered.add(r)
    }
    let sorted = sortedSessions(filtered)

    var start: Int64 = 0
    match (after) {
        case Some(v) =>
            let (key, sid) = v
            // 倒序列表里「严格排在游标之后」= 键更小，或键相同但 sessionId 更小
            start = Int64(sorted.size)
            var i: Int64 = 0
            while (i < sorted.size) {
                let k = sessionSortKey(sorted[i])
                if (k < key || (k == key && sorted[i].sessionId < sid)) {
                    start = i
                    break
                }
                i++
            }
        case None => ()
    }

    let page = ArrayList<SessionInfo>()
    let limit = if (pageSize <= 0) { Int64(sorted.size) } else { pageSize }
    var i = start
    while (i < sorted.size && page.size < limit) {
        page.add(toSessionInfo(sorted[i]))
        i++
    }
    let next: ?String = if (i < sorted.size && page.size > 0) {
        Some(encodeSessionCursor(sorted[i - 1]))
    } else {
        None
    }
    (page, next)
}
