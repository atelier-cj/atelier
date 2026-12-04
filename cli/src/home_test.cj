package cli

// 家目录解析（home.cj）的单测：重点是「HOME 缺失时不许悄悄退到当前目录」——
// 那会让配置读到空值，最后表现成 `no provider named 'default'`，根因看不出来。

import std.unittest.*
import std.unittest.testmacro.*

@Test
func homeDir_HOME为首选() {
    let h = homeDirOf(Some("/home/alice"), Some("C:\\Users\\alice"), "/sys/home")
    @Expect(h.path, "/home/alice")
    @Expect(h.source, "HOME")
}

@Test
func homeDir_HOME为空串时不算设过() {
    // Windows 上 `set HOME=` 会留下空值；拼出来就是 "/.atelier.toml"（盘符根）
    let h = homeDirOf(Some(""), Some("C:\\Users\\alice"), "/sys/home")
    @Expect(h.path, "C:\\Users\\alice")
    @Expect(h.source, "USERPROFILE")
}

@Test
func homeDir_仅USERPROFILE时用它() {
    // 资源管理器双击 / 裸 cmd 的场景：只有 USERPROFILE
    let h = homeDirOf(None, Some("C:\\Users\\alice"), "/sys/home")
    @Expect(h.path, "C:\\Users\\alice")
    @Expect(h.source, "USERPROFILE")
}

@Test
func homeDir_前两者都缺时用系统API() {
    let h = homeDirOf(None, None, "/sys/home")
    @Expect(h.path, "/sys/home")
    @Expect(h.source, "system")
}

@Test
func homeDir_全缺才退当前目录() {
    let h = homeDirOf(None, None, "")
    @Expect(h.path, ".")
    @Expect(h.source, "cwd")
}
