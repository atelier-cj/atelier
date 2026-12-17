package atelier.provider

import cjpminfo.*
import std.collection.*

// 每个产品在调用 LLM 时带自己的 User-Agent，而不是让所有仓颉调用方都落在
// stdx 的默认 CANGJIEUSERAGENT_1_1 上（对端按 UA 统计时全糊成一类）。
// 版本号从当前包 cjpm.toml 的 package.version 编译期读取。
let AtelierProviderVersion: String = @ModuleVer("0.0.0")
public let AtelierUserAgent: String = "atelier/" + AtelierProviderVersion

// 用户显式配置了 User-Agent（大小写不敏感）就原样保留，不覆盖。
public func ensureUserAgent(headers: ArrayList<String>, product: String): ArrayList<String> {
    for (h in headers) {
        match (h.indexOf(":")) {
            case Some(i) =>
                let name = h[..i].trimAscii().toAsciiLower()
                if (name == "user-agent") { return ArrayList<String>(headers) }
            case None => ()
        }
    }
    let out = ArrayList<String>(headers)
    out.add("User-Agent: " + product)
    out
}
