package atelier.session

import std.collection.*
import atelier.message.*

// SessionStore.exists：把「没有这个会话」与「会话读失败」分开。
// load 在两种情况下都抛异常，ACP 的 session/load 若一律当成空历史，
// 数据坏了也只会显示「加载成功、线程一片空白」。

@Test
func store_existsDistinguishesMissingSession() {
    let store = MemorySessionStore()
    @Expect(store.exists("s1"), false)

    store.save("s1", SessionHeader(1, "s1", 0, 0, "", "", "", None), ArrayList<Message>())
    @Expect(store.exists("s1"), true)

    store.delete("s1")
    @Expect(store.exists("s1"), false)
}

// 包装存储要转发而不是自己猜（懒打开后目标才创建）
@Test
func store_lazyExistsDelegates() {
    let inner = MemorySessionStore()
    let lazy = LazySessionStore({ => inner })
    @Expect(lazy.exists("s2"), false)
    inner.save("s2", SessionHeader(1, "s2", 0, 0, "", "", "", None), ArrayList<Message>())
    @Expect(lazy.exists("s2"), true)
}
