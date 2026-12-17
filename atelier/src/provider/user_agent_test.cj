package atelier.provider

import std.collection.*

@Test
func ensureUserAgent_addsDefaultWhenMissing() {
    let headers = ArrayList<String>()
    headers.add("X-A: 1")
    let out = ensureUserAgent(headers, AtelierUserAgent)
    @Expect(out.size, 2)
    @Expect(out[1], "User-Agent: " + AtelierUserAgent)
    // 不修改调用方传入的数组
    @Expect(headers.size, 1)
    @Expect(AtelierUserAgent.startsWith("atelier/"), true)
}

@Test
func ensureUserAgent_keepsExplicitHeaderCaseInsensitive() {
    let headers = ArrayList<String>()
    headers.add("user-agent: custom/1.0")
    let out = ensureUserAgent(headers, AtelierUserAgent)
    @Expect(out.size, 1)
    @Expect(out[0], "user-agent: custom/1.0")
}
