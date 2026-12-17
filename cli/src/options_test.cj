package cli

import std.unittest.*
import std.unittest.testmacro.*
import std.collection.*
import atelier.agent.*

func argList(items: Array<String>): Array<String> {
    items
}

@Test
func parseCliOptions_consumesLeadingModelAndKeepsCommand() {
    let opts = parseCliOptions(argList(["atelier", "--model", "deepseek/pro", "run", "--json-events", "hi"]))
    @Expect(opts.error, "")
    @Expect(opts.model, "deepseek/pro")
    @Expect(opts.provider, "")
    @Expect(opts.cmd, "run")
    @Expect(opts.args.size, 4)
    @Expect(opts.args[0], "atelier")
    @Expect(opts.args[1], "run")
    @Expect(opts.args[2], "--json-events")
    @Expect(opts.args[3], "hi")
}

@Test
func parseCliOptions_acceptsEqualsForms() {
    let opts = parseCliOptions(argList(["atelier", "--model=m1", "--provider=gw", "run", "hi"]))
    @Expect(opts.error, "")
    @Expect(opts.model, "m1")
    @Expect(opts.provider, "gw")
    @Expect(opts.cmd, "run")
    @Expect(opts.args.size, 3)
    @Expect(opts.args[2], "hi")
}

@Test
func parseCliOptions_withoutFlagsLeavesArgsUnchanged() {
    let opts = parseCliOptions(argList(["atelier", "tui", "a1", "sid1"]))
    @Expect(opts.error, "")
    @Expect(opts.cmd, "tui")
    @Expect(opts.args.size, 4)
    @Expect(opts.args[2], "a1")
    @Expect(opts.args[3], "sid1")
}

@Test
func parseCliOptions_doesNotConsumeOptionsAfterCommand() {
    // 子命令之后是用户自己的参数（run 的 prompt 可能就以 --model 开头），不能被吞
    let opts = parseCliOptions(argList(["atelier", "run", "--model", "x"]))
    @Expect(opts.model, "")
    @Expect(opts.cmd, "run")
    @Expect(opts.args.size, 4)
    @Expect(opts.args[2], "--model")
    @Expect(opts.args[3], "x")
}

@Test
func parseCliOptions_reportsMissingOrEmptyValue() {
    let missing = parseCliOptions(argList(["atelier", "--model"]))
    @Expect(missing.error != "", true)
    let empty = parseCliOptions(argList(["atelier", "--model=", "run", "hi"]))
    @Expect(empty.error != "", true)
    let missingProvider = parseCliOptions(argList(["atelier", "--provider"]))
    @Expect(missingProvider.error != "", true)
}

@Test
func parseCliOptions_onlyFlagsFallsToEmptyCommand() {
    let opts = parseCliOptions(argList(["atelier", "--model", "m1"]))
    @Expect(opts.error, "")
    @Expect(opts.cmd, "")
    @Expect(opts.args.size, 1)
}

@Test
func overrideProvider_defaultsToDefaultOnlyWhenModelGiven() {
    @Expect(overrideProvider("m1", ""), "default")
    @Expect(overrideProvider("m1", "gw"), "gw")
    @Expect(overrideProvider("", "gw"), "gw")
    @Expect(overrideProvider("", ""), "")
}

@Test
func applyAgentOverrides_updatesEveryRegisteredAgent() {
    let reg = AgentRegistry()
    reg.create("a1", AgentConfig.default().withModel("old1").withProvider("p1"))
    reg.create("a2", AgentConfig.default().withModel("old2").withProvider("p2"))
    applyAgentOverrides(reg, "m-new", "gw")
    let a1 = reg.get("a1").getOrThrow()
    let a2 = reg.get("a2").getOrThrow()
    @Expect(a1.model, "m-new")
    @Expect(a1.provider, Some("gw"))
    @Expect(a2.model, "m-new")
    @Expect(a2.provider, Some("gw"))
}

@Test
func applyAgentOverrides_createsDefaultAgentWhenAbsent() {
    let reg = AgentRegistry()
    applyAgentOverrides(reg, "m-new", "default")
    @Expect(reg.has("default"), true)
    let d = reg.get("default").getOrThrow()
    @Expect(d.model, "m-new")
    @Expect(d.provider, Some("default"))
}

@Test
func applyAgentOverrides_isNoopWithoutOverrides() {
    let reg = AgentRegistry()
    applyAgentOverrides(reg, "", "")
    @Expect(reg.has("default"), false)
    @Expect(reg.size(), 0)
}
