package atelier.acp

import std.collection.*
import std.fs.*

func mapTempDir(): String {
    Directory.createTemp(Path("/tmp")).toString()
}

func cleanupMapDir(dir: String): Unit {
    try { remove(Path(dir), recursive: true) } catch (_) { () }
}

// 新建 → active 可查；字段完整（acp id 前缀 / atelier id / cwd）
@Test
func sessionMap_newAndLookup() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let s = mgr.newSession("/tmp/proj")
    @Expect(s.acpId.startsWith("acp_"), true)
    @Expect(s.atelierId != "", true)
    @Expect(s.cwd, "/tmp/proj")
    match (mgr.lookup(s.acpId)) {
        case Some(v) =>
            @Expect(v.atelierId, s.atelierId)
            @Expect(v.acpId, s.acpId)
        case None => @Fail("lookup active session failed")
    }
    cleanupMapDir(dir)
}

// 未知 id → None
@Test
func sessionMap_lookupUnknownIsNone() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    @Expect(mgr.lookup("acp_unknown").isNone(), true)
    @Expect(mgr.getActive("acp_unknown").isNone(), true)
    cleanupMapDir(dir)
}

// dropActive（session/close）后：active 清除，lookup 从持久化恢复同 atelierId
@Test
func sessionMap_dropActiveKeepsMapping() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let s = mgr.newSession("/p")
    mgr.dropActive(s.acpId)
    @Expect(mgr.getActive(s.acpId).isNone(), true)
    match (mgr.lookup(s.acpId)) {
        case Some(v) => @Expect(v.atelierId, s.atelierId)
        case None => @Fail("mapping lost after dropActive")
    }
    cleanupMapDir(dir)
}

// deleteMapping（session/delete）后：映射彻底删除
@Test
func sessionMap_deleteMappingRemoves() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let s = mgr.newSession("/p")
    mgr.deleteMapping(s.acpId)
    @Expect(mgr.lookup(s.acpId).isNone(), true)
    @Expect(mgr.size(), Int64(0))
    cleanupMapDir(dir)
}

// 跨实例恢复：新 manager 读同一映射文件，lookup 能找回（进程重启场景）
@Test
func sessionMap_persistsAcrossInstances() {
    let dir = mapTempDir()
    let file = dir + "/map.json"
    let mgr1 = AcpSessionManager(file)
    let s = mgr1.newSession("/work")
    let mgr2 = AcpSessionManager(file)
    match (mgr2.lookup(s.acpId)) {
        case Some(v) =>
            @Expect(v.atelierId, s.atelierId)
            @Expect(v.cwd, "/work")
        case None => @Fail("mapping not persisted")
    }
    @Expect(mgr2.size(), Int64(1))
    cleanupMapDir(dir)
}

// list 反映全部记录
@Test
func sessionMap_listCounts() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let a = mgr.newSession("/a")
    let b = mgr.newSession("/b")
    @Expect(mgr.size(), Int64(2))
    @Expect(mgr.list().size, 2)
    mgr.dropActive(a.acpId)
    @Expect(mgr.size(), Int64(2))
    @Expect(b.acpId != a.acpId, true)
    cleanupMapDir(dir)
}

// 外部指定 ACP id（AcpAgent 生成的 sess_xxx）建映射：lookup 使用同一 id 寻址
@Test
func sessionMap_newSessionWithExplicitAcpId() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let s = mgr.newSessionWithId("sess_abc123", "/proj")
    @Expect(s.acpId, "sess_abc123")
    @Expect(s.atelierId != "", true)
    match (mgr.lookup("sess_abc123")) {
        case Some(v) => @Expect(v.atelierId, s.atelierId)
        case None => @Fail("explicit id lookup failed")
    }
    @Expect(mgr.lookup("sess_other").isNone(), true)
    cleanupMapDir(dir)
}

// 记一次活动：更新时间戳、标题只在为空时补（不覆盖已有标题）
@Test
func sessionMap_touchRefreshesUpdatedAtAndFillsTitleOnce() {
    let dir = mapTempDir()
    let mgr = AcpSessionManager(dir + "/map.json")
    let s = mgr.newSession("/p")
    // 建会话时就要有时间戳：否则 session/list 没有排序键
    let created = mgr.list()[0]
    @Expect(created.updatedAt != "", true)
    @Expect(created.createdAt, created.updatedAt)

    mgr.touch(s.acpId, Some("第一句"))
    @Expect(mgr.list()[0].title, Some("第一句"))

    // 已有标题不再被后续消息覆盖
    mgr.touch(s.acpId, Some("第二句"))
    @Expect(mgr.list()[0].title, Some("第一句"))

    // 未知会话：静默跳过（并发删除）
    mgr.touch("acp_unknown", Some("x"))
    cleanupMapDir(dir)
}

