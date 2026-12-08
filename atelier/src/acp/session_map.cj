package atelier.acp

import std.collection.*
import std.sync.*
import acp.{SessionStore, SessionRecord}
import opencj::ulid.nextId
import atelier.util.isoUtcNow

// ACP 会话运行时状态：ACP sessionId（外部可见） ↔ atelier 会话 id（存储侧）
public class AcpSession {
    public let acpId: String
    public let cwd: String
    public let atelierId: String
    public let createdAt: String

    public init(acpId: String, cwd: String, atelierId: String, createdAt: String) {
        this.acpId = acpId
        this.cwd = cwd
        this.atelierId = atelierId
        this.createdAt = createdAt
    }

    public init(acpId: String, cwd: String, atelierId: String) {
        this(acpId, cwd, atelierId, "")
    }

    public func withAtelierId(atelierId: String): AcpSession {
        AcpSession(this.acpId, this.cwd, atelierId, this.createdAt)
    }
}

// ACP ↔ atelier 会话映射管理：
// - 运行期：acpId → AcpSession（active 表）
// - 持久化：acp.SessionStore（JSON 文件，映射文件所在目录需由调用方保证存在），
//   供进程重启后 session/load、session/list、session/delete 恢复
public class AcpSessionManager {
    private let store: SessionStore
    private let active = HashMap<String, AcpSession>()
    private let lock = Mutex()

    public init(mappingFile: String) {
        this.store = SessionStore(mappingFile)
    }

    // 建新会话：生成 ACP id 与 atelier 会话 id，登记 active 并持久化映射
    public func newSession(cwd: String): AcpSession {
        this.newSessionWithId("acp_" + nextId(), cwd)
    }

    // 以外部给定的 ACP sessionId（AcpAgent 生成的 sess_xxx）建映射——ACP client 后续
    // prompt/load/resume 均以该 id 寻址，因此映射 key 必须与之一致
    public func newSessionWithId(acpId: String, cwd: String): AcpSession {
        let s = AcpSession(acpId, cwd, nextId())
        // 时间戳在**建映射时**就写进记录：session/list 要按最近活动排序，
        // 而旧记录没有 updatedAt 时只能回退 createdAt —— 两个都空就等于没有排序键
        let now = isoUtcNow()
        let rec = SessionRecord(s.acpId, s.cwd, s.atelierId)
        rec.createdAt = now
        rec.updatedAt = now
        synchronized(this.lock) {
            this.active[s.acpId] = s
            this.store.upsert(rec)
        }
        s
    }

    // 记一次活动：刷新 updatedAt（session/list 的排序键），标题为空时补上首句。
    // 只动映射表：列表元数据不该触发会话库读取。会话不存在时静默跳过（并发删除）。
    public func touch(acpId: String, title: ?String): Unit {
        synchronized(this.lock) {
            match (this.store.get(acpId)) {
                case Some(r) =>
                    r.updatedAt = isoUtcNow()
                    match (title) {
                        case Some(t) =>
                            if (r.title.isNone()) { r.title = Some(t) }
                        case None => ()
                    }
                    this.store.upsert(r)
                case None => ()
            }
        }
    }

    // 按 ACP id 取会话：active 优先，其次从持久化映射恢复（跨进程场景）
    public func lookup(acpId: String): ?AcpSession {
        synchronized(this.lock) {
            match (this.active.get(acpId)) {
                case Some(s) => Some(s)
                case None =>
                    match (this.store.get(acpId)) {
                        case Some(r) =>
                            let s = AcpSession(r.sessionId, r.cwd, r.backendSessionId, r.createdAt)
                            this.active[acpId] = s
                            Some(s)
                        case None => None
                    }
            }
        }
    }

    // 仅查 active（session/close 后 active 已清除；本方法用于区分「运行中」与「已归档」）
    public func getActive(acpId: String): ?AcpSession {
        synchronized(this.lock) { this.active.get(acpId) }
    }

    // session/close：清除运行期状态（持久化映射保留，供后续 load/resume）
    public func dropActive(acpId: String): Unit {
        synchronized(this.lock) { this.active.remove(acpId) }
    }

    // session/delete：删除持久化映射并清除运行期状态
    public func deleteMapping(acpId: String): Unit {
        synchronized(this.lock) {
            this.active.remove(acpId)
            this.store.delete(acpId)
        }
    }

    // 全部已记录映射（含历史，供 session/list 组装）
    public func list(): ArrayList<SessionRecord> {
        synchronized(this.lock) { this.store.list() }
    }

    // 持久化记录条数（测试/统计）
    public func size(): Int64 {
        synchronized(this.lock) { this.store.list().size }
    }
}

// 会话标题：首条用户消息的第一行，按**码点**截断到 60 个（String.size 是字节数，
// 直接按字节切会切坏 UTF-8）。只用于 session/list 展示：拿不到正文时返回 None，
// 不伪造标题（客户端据此显示"未命名"比显示错误标题好）。
public func sessionTitleOf(text: String): Option<String> {
    var line = text
    match (line.indexOf("\n")) {
        case Some(i) => line = line[0..i]
        case None => ()
    }
    line = line.trimAscii()
    if (line == "") { return None }
    let runes = line.toRuneArray()
    if (Int64(runes.size) <= 60) { return Some(line) }
    Some(String(runes[0..60]) + "…")
}
