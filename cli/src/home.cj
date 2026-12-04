package cli

import std.env.*

/**
 * 配置根目录的解析结果，带「从哪来」。
 *
 * 只关心路径时用 [path]；`source` 是给启动日志用的——Windows 上 `HOME` 常常不存在
 * （cmd / 资源管理器双击都只有 `USERPROFILE`），此时路径会退到别的来源，用户不该
 * 靠猜。静默退化成「当前目录」会表现成另一件事：配置读不到 → provider 注册表空 →
 * 报 `no provider named 'default'`，根因完全看不出来。
 */
public struct HomeDir {
    public let path: String
    public let source: String

    public init(path: String, source: String) {
        this.path = path
        this.source = source
    }
}

/**
 * 按优先级挑家目录：`HOME` → `USERPROFILE`（Windows 习惯）→ 系统 API → 当前目录。
 *
 * 空字符串按「没设」处理：Windows 上 `set HOME=` 会留下一个空值，直接拼路径会得到
 * `/.atelier.toml` 这种指向盘符根的路径。
 */
public func homeDirOf(envHome: ?String, envUserProfile: ?String, sysHome: String): HomeDir {
    if (let Some(h) <- envHome) {
        if (h != "") { return HomeDir(h, "HOME") }
    }
    if (let Some(u) <- envUserProfile) {
        if (u != "") { return HomeDir(u, "USERPROFILE") }
    }
    if (sysHome != "") { return HomeDir(sysHome, "system") }
    return HomeDir(".", "cwd")
}

/** 进程实际使用的家目录；取值来源见 [HomeDir.source]。 */
public func resolveHomeDir(): HomeDir {
    let sysHome = try { getHomeDirectory().toString() } catch (_) { "" }
    return homeDirOf(getVariable("HOME"), getVariable("USERPROFILE"), sysHome)
}
