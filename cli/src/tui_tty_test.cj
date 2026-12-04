package cli

// 交互式终端判定（tui.cj 的 interactiveTerminalReady）的单测。
//
// 关键用例是「isTTY 假、但能开 rawMode」：xisp_terminal 的 Windows 实现里 isTTY() 读的是
// enableRawMode() 才赋值的句柄，启动期恒为 false —— 只信 isTTY() 会让 TUI 在 Windows 上
// 永远起不来。

import std.unittest.*
import std.unittest.testmacro.*
import std.collection.*
import ystyle::xisp_terminal.*

class TtyProbeTerminal <: Terminal {
    private let tty: Bool
    private let canRaw: Bool
    private var raw: Bool = false

    public init(tty: Bool, canRaw: Bool) {
        this.tty = tty
        this.canRaw = canRaw
    }

    public func isTTY(): Bool { this.tty }

    public func enableRawMode(): Bool {
        if (this.canRaw) { this.raw = true }
        this.canRaw
    }

    public func disableRawMode(): Bool {
        this.raw = false
        true
    }

    public func isRawModeEnabled(): Bool { this.raw }

    public func readKey(): Option<KeyEvent> { None }

    public func getTerminalSize(): (Int64, Int64) { (80, 24) }
}

@Test
func interactiveTerminal_trueWhenIsTTY() {
    let t = TtyProbeTerminal(true, false)
    @Expect(interactiveTerminalReady(t), true)
    // isTTY 已确认就不再动终端状态：留给人后续显式开 rawMode
    @Expect(t.isRawModeEnabled(), false)
}

@Test
func interactiveTerminal_fallsBackToRawModeProbe() {
    // Windows 真终端：isTTY() 假、enableRawMode() 真
    let t = TtyProbeTerminal(false, true)
    @Expect(interactiveTerminalReady(t), true)
    @Expect(t.isRawModeEnabled(), true)
}

@Test
func interactiveTerminal_falseWhenNeitherWorks() {
    // 管道 / 重定向：两条都不成立，且不能把终端留在 raw 态
    let t = TtyProbeTerminal(false, false)
    @Expect(interactiveTerminalReady(t), false)
    @Expect(t.isRawModeEnabled(), false)
}
