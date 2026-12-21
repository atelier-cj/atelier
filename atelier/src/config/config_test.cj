package atelier.config

import jsonvalue.*
import std.collection.*
import stdx.serialization.serialization.*
import std.fs.*
import tomlcj.*
import atelier.provider.*
import atelier.context.CompactionConfig
import atelier.agent.HarnessSpec

@Test
func tomlProtocol_defaultsOffAndRoundtrip() {
    let p = TomlProtocol()
    @Expect(p.midSystemMessages, false)
    @Expect(p.deferredTools, false)
    @Expect(p.toolReferences, false)
    @Expect(p.toolSearch, false)
    @Expect(p.reasoningReplay, false)
    @Expect(p.downgradeMidSystem, false)
    @Expect(p.deferredToolNames.size, 0)

    p.midSystemMessages = true
    p.deferredTools = true
    p.toolReferences = true
    p.toolSearch = true
    p.reasoningReplay = true
    p.downgradeMidSystem = true
    p.deferredToolNames.add("mcp_*")
    let back = TomlProtocol.deserialize(p.serialize())
    @Expect(back.midSystemMessages, true)
    @Expect(back.deferredTools, true)
    @Expect(back.toolReferences, true)
    @Expect(back.toolSearch, true)
    @Expect(back.reasoningReplay, true)
    @Expect(back.downgradeMidSystem, true)
    @Expect(back.deferredToolNames.size, 1)
    @Expect(back.deferredToolNames[0], "mcp_*")
}

@Test
func withTomlProtocol_appliesOnlyExplicitSwitches() {
    let base = HarnessSpec()
    let off = withTomlProtocol(base, TomlProtocol())
    @Expect(off.protocolCapabilities.midSystemMessages, false)
    @Expect(off.protocolCapabilities.deferredTools, false)
    @Expect(off.downgradeMidSystem, false)
    @Expect(off.toolExposure.isNone(), true)

    let p = TomlProtocol()
    p.midSystemMessages = true
    p.toolSearch = true
    p.downgradeMidSystem = true
    p.deferredToolNames.add("t1")
    let on = withTomlProtocol(base, p)
    @Expect(on.protocolCapabilities.midSystemMessages, true)
    @Expect(on.protocolCapabilities.toolSearch, true)
    @Expect(on.downgradeMidSystem, true)
    @Expect(on.toolExposure.isSome(), true)
}

func makeTomlProvider(extra: DataModel): TomlProvider {
    let tp = TomlProvider()
    tp.name = "test"
    tp.providerType = "openai"
    tp.baseURL = "http://x"
    tp.apiKey = "key"
    tp.extra = extra
    tp
}

@Test
func toProviderConfig_extraStringMap() {
    // TOML: extra = { reasoning_effort = "high" }
    let extra = DataModelStruct()
        .add(field<String>("reasoning_effort", "high"))
    let tp = makeTomlProvider(extra)
    let cfg = toProviderConfig(tp)
    match (cfg.extra.get("reasoning_effort")) {
        case Some(JsonValue.String(s)) => @Expect(s, "high")
        case _ => @Fail("extra not converted")
    }
}

@Test
func toProviderConfig_extraNestedAndNumber() {
    // TOML: extra = { top_p = 0.9, response_format = { type = "json" } }
    let nested = DataModelStruct()
        .add(field<String>("type", "json"))
    let extra = DataModelStruct()
        .add(field<Float64>("top_p", 0.9))
        .add(Field("response_format", nested))
    let tp = makeTomlProvider(extra)
    let cfg = toProviderConfig(tp)
    match (cfg.extra.get("top_p")) {
        case Some(JsonValue.Number(n)) => @Expect(n, 0.9)
        case _ => @Fail("number not preserved")
    }
    match (cfg.extra.get("response_format")) {
        case Some(JsonValue.Map(m)) =>
            match (m.get("type")) {
                case Some(JsonValue.String(s)) => @Expect(s, "json")
                case _ => @Fail("nested value missing")
            }
        case _ => @Fail("nested object not converted")
    }
}

@Test
func toProviderConfig_missingExtra_returnsEmpty() {
    // 无 extra 字段 → DataModelNull → 空 map
    let tp = makeTomlProvider(DataModelNull())
    let cfg = toProviderConfig(tp)
    @Expect(cfg.extra.size, 0)
}

@Test
func toProviderConfig_fieldsCarried() {
    let tp = makeTomlProvider(DataModelNull())
    let cfg = toProviderConfig(tp)
    @Expect(cfg.`type`, "openai")
    @Expect(cfg.name, "test")
    @Expect(cfg.baseURL, "http://x")
    @Expect(cfg.apiKey, "key")
}

// 默认不跳过 TLS 校验：新增字段不得把既有配置悄悄降级成不校验
@Test
func toProviderConfig_skipTlsVerifyDefaultOff() {
    let tp = makeTomlProvider(DataModelNull())
    @Expect(toProviderConfig(tp).skipTlsVerify, false)
}

@Test
func toProviderConfig_skipTlsVerifyCarried() {
    let tp = makeTomlProvider(DataModelNull())
    tp.skipTlsVerify = true
    @Expect(toProviderConfig(tp).skipTlsVerify, true)
}

@Test
func tomlProvider_skipTlsVerifyRoundTrip() {
    let tp = makeTomlProvider(DataModelNull())
    tp.skipTlsVerify = true
    @Expect(TomlProvider.deserialize(tp.serialize()).skipTlsVerify, true)
}

// 配置文件路径：[[provider]] skipTlsVerify = true 必须一路走到 ProviderConfig
@Test
func tomlConfig_skipTlsVerifyFromTomlText() {
    let content = "[[provider]]\nname = \"win\"\ntype = \"openai\"\n" +
        "baseURL = \"https://api.deepseek.com\"\napiKey = \"k\"\nskipTlsVerify = true\n"
    let path = writeTomlTemp(content)
    let cfg = unmarshal<TomlConfig>(path)
    remove(Path(path))
    @Expect(cfg.provider.size, 1)
    @Expect(cfg.provider[0].skipTlsVerify, true)
    @Expect(toProviderConfig(cfg.provider[0]).skipTlsVerify, true)
}

// 配置文件里没写该字段 → 保持系统 CA 校验
@Test
func tomlConfig_skipTlsVerifyAbsentStaysOff() {
    let content = "[[provider]]\nname = \"linux\"\ntype = \"openai\"\n" +
        "baseURL = \"https://api.deepseek.com\"\napiKey = \"k\"\n"
    let path = writeTomlTemp(content)
    let cfg = unmarshal<TomlConfig>(path)
    remove(Path(path))
    @Expect(cfg.provider.size, 1)
    @Expect(cfg.provider[0].skipTlsVerify, false)
}

@Test
func tomlProvider_serializeDeserializeRoundTrip() {
    let extra = DataModelStruct()
        .add(field<Int64>("max_tokens", 100))
        .add(field<String>("reasoning_effort", "high"))
    let tp = makeTomlProvider(extra)

    // serialize → deserialize round-trip
    let dm = tp.serialize()
    let tp2 = TomlProvider.deserialize(dm)
    match (tp2.extra) {
        case dms: DataModelStruct =>
            match (dms.get("max_tokens")) {
                case di: DataModelInt => @Expect(di.getValue(), 100)
                case _ => @Fail("max_tokens lost")
            }
            match (dms.get("reasoning_effort")) {
                case ds: DataModelString => @Expect(ds.getValue(), "high")
                case _ => @Fail("reasoning_effort lost")
            }
        case _ => @Fail("extra not preserved as DataModelStruct")
    }
}

var tempFileSeq: Int64 = 0

func writeTomlTemp(content: String): String {
    tempFileSeq++
    let path = "/tmp/atelier_config_test_${tempFileSeq}.toml"
    if (exists(Path(path))) { remove(Path(path)) }
    let f = File(Path(path), Write)
    f.write(content.toArray())
    f.close()
    path
}

@Test
func tomlAgent_compactionParse() {
    // TOML 文本：[[agent]] + [agent.compaction] 嵌套表（文档示例格式，单行 \n 转义模板）
    let content = "[[agent]]\nname = \"test\"\nmodel = \"gpt-4o\"\n\n[agent.compaction]\nenabled = false\nthresholdRatio = 0.75\nheadroomTokens = 4096\nretainRatio = 0.2\nmaxOverflowRetries = 2\npromptTemplate = \"压缩以下对话：\\n{{conversation}}\"\nsummaryModel = \"deepseek-chat\"\n\n[agent.compaction.outputSchema]\nrequired = [\"goal\"]\ntypes = { goal = \"string\" }\n"
    let path = writeTomlTemp(content)
    let cfg = unmarshal<TomlConfig>(path)
    remove(Path(path))

    @Expect(cfg.agent.size, 1)
    match (cfg.agent[0].compaction) {
        case Some(tc) =>
            match (tc.enabled) {
                case Some(b) => @Expect(b, false)
                case None => @Fail("enabled missing")
            }
            match (tc.thresholdRatio) {
                case Some(v) => @Expect(v, 0.75)
                case None => @Fail("thresholdRatio missing")
            }
            match (tc.headroomTokens) {
                case Some(v) => @Expect(v, 4096)
                case None => @Fail("headroomTokens missing")
            }
            match (tc.retainRatio) {
                case Some(v) => @Expect(v, 0.2)
                case None => @Fail("retainRatio missing")
            }
            match (tc.maxOverflowRetries) {
                case Some(v) => @Expect(v, 2)
                case None => @Fail("maxOverflowRetries missing")
            }
            match (tc.promptTemplate) {
                case Some(s) =>
                    @Expect(s.contains("压缩以下对话"), true)
                    @Expect(s.contains("{{conversation}}"), true)
                case None => @Fail("promptTemplate missing")
            }
            match (tc.summaryModel) {
                case Some(s) => @Expect(s, "deepseek-chat")
                case None => @Fail("summaryModel missing")
            }
            match (tc.outputSchema) {
                case dms: DataModelStruct =>
                    match (dms.get("required")) {
                        case seq: DataModelSeq =>
                            @Expect(seq.getItems().size, 1)
                            match (seq.getItems()[0]) {
                                case s: DataModelString => @Expect(s.getValue(), "goal")
                                case _ => @Fail("required element not string")
                            }
                        case _ => @Fail("required missing")
                    }
                    match (dms.get("types")) {
                        case types: DataModelStruct =>
                            match (types.get("goal")) {
                                case s: DataModelString => @Expect(s.getValue(), "string")
                                case _ => @Fail("types.goal missing")
                            }
                        case _ => @Fail("types missing")
                    }
                case _ => @Fail("outputSchema not parsed as struct")
            }
        case None => @Fail("compaction not parsed")
    }
}

@Test
func tomlAgent_compactionParseMultiline() {
    // 多行字符串模板（ASCII 行尾；tomlcj 1.0.0 对中文行尾的多行字符串有 utf8 缺陷，见记忆）
    let content = "[[agent]]\nname = \"multi\"\n\n[agent.compaction]\npromptTemplate = \"\"\"\nSummarize:\n{{conversation}}\n\"\"\"\n"
    let path = writeTomlTemp(content)
    let cfg = unmarshal<TomlConfig>(path)
    remove(Path(path))

    match (cfg.agent[0].compaction) {
        case Some(tc) =>
            match (tc.promptTemplate) {
                case Some(s) =>
                    @Expect(s.contains("Summarize:"), true)
                    @Expect(s.contains("{{conversation}}"), true)
                case None => @Fail("promptTemplate missing")
            }
        case None => @Fail("compaction not parsed")
    }
}

@Test
func tomlAgent_compactionSerializeRoundTrip() {
    // serialize → deserialize 往返不丢失 compaction 字段
    let ta = TomlAgent()
    ta.name = "rt"
    let tc = TomlCompaction()
    tc.enabled = Some(true)
    tc.thresholdRatio = Some(0.7)
    tc.headroomTokens = Some(Int64(2048))
    tc.retainTokens = Some(Int64(1024))
    ta.compaction = Some(tc)
    let dm = ta.serialize()
    let back = TomlAgent.deserialize(dm)
    match (back.compaction) {
        case Some(c) =>
            match (c.enabled) {
                case Some(b) => @Expect(b, true)
                case None => @Fail("enabled lost")
            }
            match (c.thresholdRatio) {
                case Some(v) => @Expect(v, 0.7)
                case None => @Fail("thresholdRatio lost")
            }
            match (c.headroomTokens) {
                case Some(v) => @Expect(v, 2048)
                case None => @Fail("headroomTokens lost")
            }
            match (c.retainTokens) {
                case Some(v) => @Expect(v, 1024)
                case None => @Fail("retainTokens lost")
            }
        case None => @Fail("compaction lost in round-trip")
    }
}

@Test
func agentConfigFrom_compactionMapping() {
    // TomlCompaction 全部字段 → AgentConfig.compaction 映射（含 outputSchema DataModel→JsonValue）
    let ta = TomlAgent()
    ta.name = "t1"
    ta.model = "gpt-4o"
    let tc = TomlCompaction()
    tc.enabled = Some(false)
    tc.thresholdRatio = Some(0.7)
    tc.headroomTokens = Some(Int64(4096))
    tc.retainTokens = Some(Int64(8000))
    tc.maxOverflowRetries = Some(Int64(0))
    tc.promptTemplate = Some("自定义压缩模板")
    tc.summaryModel = Some("deepseek-chat")
    let schema = DataModelStruct()
        .add(field<String>("type", "object"))
        .add(field<Bool>("additionalProperties", false))
    tc.outputSchema = schema
    ta.compaction = Some(tc)

    let cfg = agentConfigFrom(ta)
    match (cfg.compaction) {
        case Some(c) =>
            @Expect(c.enabled, false)
            @Expect(c.thresholdRatio, 0.7)
            @Expect(c.headroomTokens, 4096)
            match (c.retainTokens) {
                case Some(v) => @Expect(v, 8000)
                case None => @Fail("retainTokens missing")
            }
            @Expect(c.maxOverflowRetries, 0)
            @Expect(c.promptTemplate, "自定义压缩模板")
            match (c.summaryModel) {
                case Some(s) => @Expect(s, "deepseek-chat")
                case None => @Fail("summaryModel missing")
            }
            match (c.outputSchema) {
                case Some(JsonValue.Map(m)) =>
                    match (m.get("type")) {
                        case Some(JsonValue.String(s)) => @Expect(s, "object")
                        case _ => @Fail("schema type missing")
                    }
                    match (m.get("additionalProperties")) {
                        case Some(JsonValue.Boolean(b)) => @Expect(b, false)
                        case _ => @Fail("schema bool missing")
                    }
                case _ => @Fail("outputSchema not converted to JsonValue")
            }
        case None => @Fail("compaction not mapped")
    }
}

@Test
func agentConfigFrom_compactionPartialDefaults() {
    // 只配 enabled，其余字段回落 CompactionConfig 默认值
    let ta = TomlAgent()
    ta.name = "t2"
    let tc = TomlCompaction()
    tc.enabled = Some(true)
    ta.compaction = Some(tc)

    let cfg = agentConfigFrom(ta)
    let def = CompactionConfig()
    match (cfg.compaction) {
        case Some(c) =>
            @Expect(c.enabled, true)
            @Expect(c.thresholdRatio, def.thresholdRatio)
            @Expect(c.headroomTokens, def.headroomTokens)
            @Expect(c.retainRatio, def.retainRatio)
            @Expect(c.retainTokens, def.retainTokens)
            @Expect(c.maxOverflowRetries, def.maxOverflowRetries)
            @Expect(c.promptTemplate, def.promptTemplate)
            match (c.outputSchema) {
                case None => ()
                case Some(_) => @Fail("expected outputSchema to be None")
            }
            @Expect(c.summaryModel, None)
        case None => @Fail("compaction not mapped")
    }
}

@Test
func agentConfigFrom_noCompactionNone() {
    let ta = TomlAgent()
    ta.name = "t3"
    let cfg = agentConfigFrom(ta)
    match (cfg.compaction) {
        case None => ()
        case Some(_) => @Fail("expected compaction to be None")
    }
}

// TOML mcpServer env（数组字符串 "K=V"）→ McpServerConfig.env
@Test
public func config_mcpServerEnvParsing() {
    let t = TomlMcpServer()
    t.name = "svc"
    t.transport = "stdio"
    t.command = "server-tool"
    t.envList.add("API_TOKEN=secret")
    t.envList.add("EMPTY_KEY=")      // 空值保留空串
    t.envList.add("no-separator")    // 无分隔符跳过
    let cfg = t.toMcpServerConfig()
    @Expect(cfg.env.size, 2)
    match (cfg.env.get("API_TOKEN")) {
        case Some(v) => @Expect(v, "secret")
        case None => @Fail("env API_TOKEN lost")
    }
    match (cfg.env.get("EMPTY_KEY")) {
        case Some(v) => @Expect(v, "")
        case None => @Fail("env EMPTY_KEY lost")
    }
    @Expect(cfg.env.get("no-separator").isNone(), true)
    // headers 不受影响
    @Expect(cfg.headers.size, 0)
}

// ═══════ PTC 配置：TOML → AgentConfig 的传递链 ═══════════════════════════
// 这条链有三段（TomlAgent 反序列化 → agentConfigFrom → runtime），任何一段漏字段
// 都会表现为「配置写了但不生效」，且不会报错——因此逐段都要有用例守住。

@Test
func tomlAgent_ptcFieldsRoundTrip() {
    let a = TomlAgent()
    a.name = "coder"
    a.toolPresentation = "ptc"
    a.ptcTimeoutSeconds = 45
    a.ptcMaxSubCalls = 12
    a.toolTimeout = 7

    let dm = a.serialize()
    // 往返即可覆盖「serialize 漏字段」：漏了 deserialize 会落回默认值，下面的断言会失败
    let back = TomlAgent.deserialize(dm)
    @Expect(back.toolPresentation, "ptc")
    @Expect(back.ptcTimeoutSeconds, Int64(45))
    @Expect(back.ptcMaxSubCalls, Int64(12))
    @Expect(back.toolTimeout, Int64(7))
}

@Test
func tomlAgent_missingPtcFieldsUseDefaults() {
    // 旧配置没有这三个字段：必须照常加载并落到与字段声明一致的默认值
    let dm = DataModelStruct()
        .add(field<String>("name", "legacy"))
        .add(field<String>("model", "gpt-4o"))
    let a = TomlAgent.deserialize(dm)
    @Expect(a.name, "legacy")
    @Expect(a.toolPresentation, "native")
    @Expect(a.ptcTimeoutSeconds, Int64(30))
    @Expect(a.ptcMaxSubCalls, Int64(64))
    @Expect(a.toolTimeout, Int64(30))
}

@Test
func agentConfigFrom_carriesPtcFields() {
    let a = TomlAgent()
    a.name = "coder"
    a.toolPresentation = "ptc"
    a.ptcTimeoutSeconds = 45
    a.ptcMaxSubCalls = 12

    let cfg = agentConfigFrom(a)
    @Expect(cfg.toolPresentation.toString(), "ptc")
    @Expect(cfg.ptcTimeoutSeconds, UInt32(45))
    @Expect(cfg.ptcMaxSubCalls, UInt32(12))
}

@Test
func agentConfigFrom_carriesToolTimeout() {
    let a = TomlAgent()
    a.toolTimeout = 7
    @Expect(agentConfigFrom(a).toolTimeout, UInt32(7))
}

@Test
func agentConfigFrom_carriesSideEffectToolTimeout() {
    let a = TomlAgent()
    a.sideEffectToolTimeout = 45
    @Expect(agentConfigFrom(a).sideEffectToolTimeout, UInt32(45))
}

@Test
func agentConfigFrom_zeroSideEffectTimeoutMeansUnbounded() {
    // 0 = 该类不限时，同样是显式选择
    let a = TomlAgent()
    a.sideEffectToolTimeout = 0
    @Expect(agentConfigFrom(a).sideEffectToolTimeout, UInt32(0))
}

@Test
func agentConfigFrom_defaultSideEffectTimeoutIsWiderThanReadOnly() {
    // 有副作用那一类默认宽一个量级：构建/安装这类正常耗时本就长，
    // 且这一类的超时意味着「结果未知」，代价比读类大
    let cfg = agentConfigFrom(TomlAgent())
    @Expect(cfg.toolTimeout, UInt32(30))
    @Expect(cfg.sideEffectToolTimeout, UInt32(300))
}

@Test
func tomlAgent_sideEffectToolTimeoutRoundTrip() {
    let a = TomlAgent()
    a.sideEffectToolTimeout = 45
    @Expect(TomlAgent.deserialize(a.serialize()).sideEffectToolTimeout, Int64(45))
}

@Test
func agentConfigFrom_zeroToolTimeoutMeansUnbounded() {
    // 0 = 不限时是使用者的显式选择，不能被「像笔误就回落默认」的规则改掉
    let a = TomlAgent()
    a.toolTimeout = 0
    @Expect(agentConfigFrom(a).toolTimeout, UInt32(0))
}

@Test
func agentConfigFrom_negativeToolTimeoutFallsBack() {
    let a = TomlAgent()
    a.toolTimeout = -5
    @Expect(agentConfigFrom(a).toolTimeout, UInt32(30))
}

@Test
func agentConfigFrom_defaultsStayNative() {
    let cfg = agentConfigFrom(TomlAgent())
    // 缺省必须保持现网行为
    @Expect(cfg.toolPresentation.toString(), "native")
    @Expect(cfg.ptcTimeoutSeconds, UInt32(30))
    @Expect(cfg.ptcMaxSubCalls, UInt32(64))
}

@Test
func agentConfigFrom_unknownPresentationFallsBackToNative() {
    let a = TomlAgent()
    a.toolPresentation = "PTC"          // 大小写写错
    @Expect(agentConfigFrom(a).toolPresentation.toString(), "native")

    let b = TomlAgent()
    b.toolPresentation = "nonsense"
    @Expect(agentConfigFrom(b).toolPresentation.toString(), "native")

    let c = TomlAgent()
    c.toolPresentation = "both"
    @Expect(agentConfigFrom(c).toolPresentation.toString(), "both")
}

@Test
func ptcBudget_clampsInvalidValues() {
    // 配置笔误应退化为默认值，而不是让构造抛异常把整个 Agent 拖垮
    @Expect(ptcBudget(45, UInt32(30)), UInt32(45))
    @Expect(ptcBudget(0, UInt32(30)), UInt32(30))
    @Expect(ptcBudget(-5, UInt32(30)), UInt32(30))
    @Expect(ptcBudget(4294967296, UInt32(30)), UInt32(30))
}

@Test
func agentConfigFrom_invalidBudgetsFallBack() {
    let a = TomlAgent()
    a.ptcTimeoutSeconds = 0
    a.ptcMaxSubCalls = -1
    let cfg = agentConfigFrom(a)
    @Expect(cfg.ptcTimeoutSeconds, UInt32(30))
    @Expect(cfg.ptcMaxSubCalls, UInt32(64))
}

// 回合/输出预算从 TOML 配置读取（此前硬编码 20 轮 / 4096 token，长任务被截断却调不了）；
// maxLengthContinuations 允许显式 0（= 截断即结束），负数与越界回落默认值。
@Test
func agentConfigFrom_turnAndOutputBudgets() {
    let ta = TomlAgent()
    ta.name = "budget"
    ta.model = "deepseek-chat"
    ta.maxTurns = 60
    ta.maxOutputTokens = 8192
    ta.maxLengthContinuations = 5

    let cfg = agentConfigFrom(ta)
    @Expect(cfg.maxTurns, UInt32(60))
    @Expect(cfg.maxOutputTokens, UInt32(8192))
    @Expect(cfg.maxLengthContinuations, UInt32(5))

    // 默认值：未配置时保持 20 轮 / 4096 token / 续跑 3 次
    let def = agentConfigFrom(TomlAgent())
    @Expect(def.maxTurns, UInt32(20))
    @Expect(def.maxOutputTokens, UInt32(4096))
    @Expect(def.maxLengthContinuations, UInt32(3))

    // 显式 0：不续跑
    let off = TomlAgent()
    off.maxLengthContinuations = 0
    @Expect(agentConfigFrom(off).maxLengthContinuations, UInt32(0))

    // 笔误（负数）回落默认值，不让 Agent 起不来
    let bad = TomlAgent()
    bad.maxTurns = -1
    bad.maxOutputTokens = 0
    bad.maxLengthContinuations = -3
    let fixed = agentConfigFrom(bad)
    @Expect(fixed.maxTurns, UInt32(20))
    @Expect(fixed.maxOutputTokens, UInt32(4096))
    @Expect(fixed.maxLengthContinuations, UInt32(3))
}

// 温度从 TOML 读取（此前硬编码 0.7）：允许 0（确定性），越界回落默认值。
@Test
func agentConfigFrom_temperature() {
    let ta = TomlAgent()
    ta.temperature = 0.2
    @Expect(agentConfigFrom(ta).temperature, Float32(0.2))

    let zero = TomlAgent()
    zero.temperature = 0.0
    @Expect(agentConfigFrom(zero).temperature, Float32(0.0))

    let bad = TomlAgent()
    bad.temperature = 3.5
    @Expect(agentConfigFrom(bad).temperature, Float32(0.7))
}

// 收尾前自验：TOML 可配（0 = 关闭，负数回落 0）。
@Test
func agentConfigFrom_verifyPasses() {
    let ta = TomlAgent()
    ta.maxVerifyPasses = 2
    @Expect(agentConfigFrom(ta).maxVerifyPasses, UInt32(2))

    @Expect(agentConfigFrom(TomlAgent()).maxVerifyPasses, UInt32(0))

    let bad = TomlAgent()
    bad.maxVerifyPasses = -1
    @Expect(agentConfigFrom(bad).maxVerifyPasses, UInt32(0))
}

// ---------- 上下文窗口：声明在端点（provider × model）上 ----------

func writeTempToml(body: String): String {
    let dir = "/tmp/atelier-cfg-test-model-window"
    try { Directory.create(Path(dir), recursive: true) } catch (_) { () }
    let file = dir + "/config.toml"
    let f = File(file, OpenMode.Write)
    f.write(body.toArray())
    f.close()
    file
}

@Test
func withTomlProviderModels_appliesEndpointWindows() {
    var providers = ArrayList<TomlProvider>()
    let p = TomlProvider()
    p.name = "proxy"
    let m = TomlProviderModel()
    m.name = "vendor-model"
    m.contextWindow = 32768
    p.model.add(m)
    // 两个字段都没声明 = 整条跳过
    let bogus = TomlProviderModel()
    bogus.name = "gpt-4o"
    bogus.contextWindow = 0
    bogus.maxTokens = 0
    p.model.add(bogus)
    providers.add(p)

    let spec = withTomlProviderModels(HarnessSpec(), providers)
    @Expect(spec.models.windowFor("proxy", "vendor-model"), Some(32768))
    // 端点层与模型名层互不干扰：别的端点上没有这条声明
    @Expect(spec.models.windowFor("other", "vendor-model"), None)
    // 未声明（maxTokens = 0）的那笔不写成"完成预算 0"
    match (spec.models.infoFor("proxy", "vendor-model")) {
        case Some(info) =>
            @Expect(info.contextWindow, 32768)
            @Expect(info.maxTokens, 0)
        case None => @Fail("endpoint declaration missing")
    }
    // 原装配束不受影响
    @Expect(HarnessSpec().models.windowFor("proxy", "vendor-model"), None)
}

// ---------- provider × model：模型事实挂在端点上 ----------

@Test
func tomlProviderModel_nestedTableParses() {
    // 形状：模型表嵌在它所属的 provider 里（同一个模型名走不同端点可以是不同窗口）
    let file = writeTempToml("""
[[provider]]
name = "deepseek"
baseURL = "https://api.deepseek.com"
apiKey = "k"

  [[provider.model]]
  name = "deepseek-chat"
  contextWindow = 65536

  [[provider.model]]
  name = "deepseek-reasoner"
  contextWindow = 65536

[[provider]]
name = "proxy"
baseURL = "https://proxy.internal/v1"

  [[provider.model]]
  name = "deepseek-chat"
  contextWindow = 32768
""")
    let cfg = unmarshal<TomlConfig>(file)
    @Expect(cfg.provider.size, 2)
    @Expect(cfg.provider[0].name, "deepseek")
    @Expect(cfg.provider[0].model.size, 2)
    @Expect(cfg.provider[0].model[0].name, "deepseek-chat")
    @Expect(cfg.provider[0].model[0].contextWindow, 65536)
    @Expect(cfg.provider[1].name, "proxy")
    @Expect(cfg.provider[1].model.size, 1)
    // 同名模型在不同端点下各有一个窗口 —— 这正是不能只按模型名做键的原因
    @Expect(cfg.provider[1].model[0].contextWindow, 32768)
}




// ===================== A2A 认证配置 =====================

@Test
public func tomlA2a_roundTripsThroughDataModel() {
    let cfg = TomlA2a()
    cfg.auth = true
    cfg.token = "tok-1"
    cfg.apiKeyHeader = "X-Custom-Key"

    let back = TomlA2a.deserialize(cfg.serialize())
    @Expect(back.auth, true)
    @Expect(back.token, "tok-1")
    @Expect(back.apiKeyHeader, "X-Custom-Key")
}

@Test
public func tomlA2a_defaultsAreAnonymous() {
    let cfg = TomlA2a()
    @Expect(cfg.auth, false)
    @Expect(cfg.token, "")
    // 未配置时 [a2a] 段缺省即匿名形态
    let config = TomlConfig()
    @Expect(config.a2a.auth, false)
}

@Test
public func resolveA2aTokens_prefersConfiguredToken() {
    let cfg = TomlA2a()
    cfg.auth = true
    cfg.token = "tok-from-toml"

    let m = resolveA2aTokens(cfg)
    @Expect(m.size, 1)
    @Expect(m.get("tok-from-toml"), Some("client"))
}

@Test
public func resolveA2aTokens_singlePrincipalName() {
    // 单 token 形态下 principal 固定为 "client"
    let cfg = TomlA2a()
    cfg.token = "abc"
    let m = resolveA2aTokens(cfg)
    @Expect(m.get("abc"), Some("client"))
}

@Test
public func resolveA2aApiKeyHeader_fallsBackToDefault() {
    let cfg = TomlA2a()
    @Expect(resolveA2aApiKeyHeader(cfg), "X-API-Key")
    cfg.apiKeyHeader = "X-My-Key"
    @Expect(resolveA2aApiKeyHeader(cfg), "X-My-Key")
}


@Test
public func tomlA2a_carriesListenAndPublicUrl() {
    let cfg = TomlA2a()
    cfg.listen = "0.0.0.0"
    cfg.publicUrl = "https://agent.example.com"
    let back = TomlA2a.deserialize(cfg.serialize())
    @Expect(back.listen, "0.0.0.0")
    @Expect(back.publicUrl, "https://agent.example.com")
}

@Test
public func resolveA2aListen_prefersTomlThenFallback() {
    let cfg = TomlA2a()
    // 未配置：用调用方兜底（默认 127.0.0.1）
    @Expect(resolveA2aListen(cfg, "127.0.0.1"), "127.0.0.1")
    // LB 在别的容器/主机时需要 0.0.0.0
    cfg.listen = "0.0.0.0"
    @Expect(resolveA2aListen(cfg, "127.0.0.1"), "0.0.0.0")
}

@Test
public func resolveA2aPublicUrl_trimsTrailingSlashOnly() {
    let cfg = TomlA2a()
    // 未配置对外地址：按监听地址兜底
    @Expect(resolveA2aPublicUrl(cfg, "http://127.0.0.1:8931"), "http://127.0.0.1:8931")
    // 尾斜杠会导致拼出 "//message:send"
    cfg.publicUrl = "https://agent.example.com/"
    @Expect(resolveA2aPublicUrl(cfg, "http://127.0.0.1:8931"), "https://agent.example.com")
    cfg.publicUrl = "  https://a.example.com/base//  "
    @Expect(resolveA2aPublicUrl(cfg, "x"), "https://a.example.com/base")
}

// ===================== apiKey 的 ${VAR} 展开 =====================
// 文档（docs/configuration.md）从第一版起就写着 apiKey 支持 ${ENV_VAR}，但实现只反序列化
// 就把字面量交给 provider —— 密钥不落盘的做法失效，且故障表现为与根因无关的 401。

func envOf(pairs: Array<(String, String)>): (String) -> Option<String> {
    let m = HashMap<String, String>()
    for ((k, v) in pairs) { m[k] = v }
    { k: String => m.get(k) }
}

@Test
public func expandEnvRefs_replacesKnownVariable() {
    let (out, missing) = expandEnvRefs("\${A}/v1", envOf([("A", "sk-1")]))
    @Expect(out, "sk-1/v1")
    @Expect(missing.size, 0)
}

@Test
public func expandEnvRefs_multipleReferences() {
    let (out, missing) = expandEnvRefs("\${H}://x/\${P}", envOf([("H", "http"), ("P", "9")]))
    @Expect(out, "http://x/9")
    @Expect(missing.size, 0)
}

@Test
public func expandEnvRefs_unsetBecomesEmptyAndIsReported() {
    // 保留字面量等于把它当密钥发出去（实测服务端报「key 以 EY) 结尾」），
    // 所以展开为空串并回报变量名，由调用方留痕
    let (out, missing) = expandEnvRefs("pre-\${NOPE}-post", envOf([]))
    @Expect(out, "pre--post")
    @Expect(missing.size, 1)
    @Expect(missing[0], "NOPE")
}

@Test
public func expandEnvRefs_unsetMixedWithSet() {
    let (out, missing) = expandEnvRefs("\${A}\${B}", envOf([("A", "1")]))
    @Expect(out, "1")
    @Expect(missing.size, 1)
    @Expect(missing[0], "B")
}

@Test
public func expandEnvRefs_plainValueUntouched() {
    let (out, missing) = expandEnvRefs("sk-plain-key", envOf([]))
    @Expect(out, "sk-plain-key")
    @Expect(missing.size, 0)
}

@Test
public func expandEnvRefs_nonReferenceBracesUntouched() {
    // 不是引用的形态一律原样保留：静默改写会把「我写的就是这个值」变成错
    for (raw in ["\${}", "\${1A}", "\${A", "a\${b", "\$A", "plain"]) {
        let (out, missing) = expandEnvRefs(raw, envOf([("A", "x")]))
        @Expect(out, raw)
        @Expect(missing.size, 0)
    }
}

@Test
public func expandEnvRefs_valueWithNonAsciiTextSurvives() {
    // String.size 是字节数：按字节扫描/切片会切碎多字节字符
    let (out, _) = expandEnvRefs("前缀\${A}后缀", envOf([("A", "中间")]))
    @Expect(out, "前缀中间后缀")
}

@Test
public func toProviderConfig_plainApiKeyPassesThrough() {
    // 不含引用的 apiKey 不受展开影响（ollama 这类无密钥端点也走这条路径）
    let tp = TomlProvider()
    tp.name = "p"
    tp.providerType = "openai"
    tp.baseURL = "http://x"
    tp.apiKey = "sk-plain"
    @Expect(toProviderConfig(tp).apiKey, "sk-plain")
}

// 配置读不到时的退化必须能说清原因：启动日志靠它点出「实际用的是默认配置」，
// 否则「配置写错了」与「配置没找到」在终端上都只表现为 provider 找不到
@Test
func loadTomlReport_missingFileSaysNotFound() {
    let path = "/tmp/atelier_config_test_missing.toml"
    if (exists(Path(path))) { remove(Path(path)) }
    let (cfg, issue) = loadTomlReport(path)
    @Expect(cfg.provider.size, 0)
    match (issue) {
        case Some(reason) => @Expect(reason, "not found")
        case None => @Fail("missing file should be reported")
    }
}

@Test
func loadTomlReport_okFileHasNoIssue() {
    let content = "[[provider]]\nname = \"p\"\nbaseURL = \"http://x\"\napiKey = \"k\"\n"
    let path = writeTomlTemp(content)
    let (cfg, issue) = loadTomlReport(path)
    remove(Path(path))
    @Expect(cfg.provider.size, 1)
    match (issue) {
        case Some(reason) => @Fail("unexpected issue: " + reason)
        case None => ()
    }
}

@Test
func loadTomlReport_parseFailureCarriesReason() {
    // 非法 TOML（表头少一个方括号）：必须带出原因，且仍是可用的默认配置
    let path = writeTomlTemp("[[provider]\nname = \"p\"\n")
    let (cfg, issue) = loadTomlReport(path)
    remove(Path(path))
    @Expect(cfg.provider.size, 0)
    match (issue) {
        case Some(reason) => @Expect(reason.startsWith("parse failed:"), true)
        case None => @Fail("bad toml should be reported")
    }
}

@Test
func toProviderConfig_addsDefaultUserAgent() {
    let tp = makeTomlProvider(DataModelNull())
    let cfg = toProviderConfig(tp)
    var found = false
    for (h in cfg.headers) {
        if (h == "User-Agent: " + AtelierUserAgent) { found = true }
    }
    @Expect(found, true)
}

@Test
func toProviderConfig_keepsExplicitUserAgent() {
    let tp = makeTomlProvider(DataModelNull())
    tp.headers.add("User-Agent: custom/1.0")
    let cfg = toProviderConfig(tp)
    @Expect(cfg.headers.size, 1)
    @Expect(cfg.headers[0], "User-Agent: custom/1.0")
}
