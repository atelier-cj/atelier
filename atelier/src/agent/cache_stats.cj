package atelier.agent

import atelier.message.TokenUsage
import std.collection.*
import std.sync.Mutex

/** 累计的 prompt cache 观测值（只读快照）。 */
public struct CacheStats {
    public let hitTokens: Int64
    public let inputTokens: Int64
    public let cacheWriteTokens: Int64
    public let requests: Int64

    public init(hitTokens!: Int64 = 0, inputTokens!: Int64 = 0,
        cacheWriteTokens!: Int64 = 0, requests!: Int64 = 0) {
        this.hitTokens = hitTokens
        this.inputTokens = inputTokens
        this.cacheWriteTokens = cacheWriteTokens
        this.requests = requests
    }

    public func hitRatePercent(): Int64 {
        if (this.inputTokens <= 0) { return 0 }
        this.hitTokens * 100 / this.inputTokens
    }
}

/**
 * 可选的共享缓存统计（由 HarnessSpec.withCacheStats 挂载；默认不挂载）。
 *
 * runtime 是 per-run 创建的，跨 run 的累计必须由宿主共享一份 registry。
 * 只读观测，不改变请求形状或压缩策略。
 */
public class CacheStatsRegistry {
    private let lock = Mutex()
    private var hitTokens: Int64 = 0
    private var inputTokens: Int64 = 0
    private var cacheWriteTokens: Int64 = 0
    private var requests: Int64 = 0
    private let bySession = HashMap<String, CacheStats>()

    public init() {}

    public func record(sessionId: String, usage: TokenUsage): Unit {
        this.lock.lock()
        try {
            this.hitTokens += usage.cacheReadTokens
            this.inputTokens += usage.inputTokens
            this.cacheWriteTokens += usage.cacheWriteTokens
            this.requests++
            let prev = match (this.bySession.get(sessionId)) {
                case Some(s) => s
                case None => CacheStats()
            }
            this.bySession[sessionId] = CacheStats(
                hitTokens: prev.hitTokens + usage.cacheReadTokens,
                inputTokens: prev.inputTokens + usage.inputTokens,
                cacheWriteTokens: prev.cacheWriteTokens + usage.cacheWriteTokens,
                requests: prev.requests + 1)
        } finally {
            this.lock.unlock()
        }
    }

    public func total(): CacheStats {
        this.lock.lock()
        try {
            CacheStats(hitTokens: this.hitTokens, inputTokens: this.inputTokens,
                cacheWriteTokens: this.cacheWriteTokens, requests: this.requests)
        } finally {
            this.lock.unlock()
        }
    }

    public func forSession(sessionId: String): CacheStats {
        this.lock.lock()
        try {
            match (this.bySession.get(sessionId)) {
                case Some(s) => s
                case None => CacheStats()
            }
        } finally {
            this.lock.unlock()
        }
    }

    public func reset(): Unit {
        this.lock.lock()
        try {
            this.hitTokens = 0
            this.inputTokens = 0
            this.cacheWriteTokens = 0
            this.requests = 0
            this.bySession.clear()
        } finally {
            this.lock.unlock()
        }
    }
}
