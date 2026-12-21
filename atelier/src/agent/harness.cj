package atelier.agent

import std.collection.*
import std.env.getVariable
import stdx.log.*
import atelier.message.*
import atelier.tool.*
import atelier.tool.builtin.{ReadFileTool, WriteFileTool, EditFileTool, BashTool, GrepTool, GlobTool,
    TodoTool, AskUserTool, UseSkillsTool}
import atelier.provider.*
import atelier.session.*
import atelier.skill.*
import atelier.trust.*
import atelier.context.ModelContextRegistry
import atelier.context.PromptSegmentContributor
import atelier.context.{Compactor, BasicCompactor}
import atelier.event.EventStream

/**
 * 装配束：一次说清「这个 Harness 由哪些组件构成」。
 *
 * 定位是**值**，不是容器 —— 宿主在组合根显式装一次，之后用 `with*` 派生（浅拷贝，
 * 组件本身是引用），而不是让运行期去发现/注入：
 *
 * - 开箱即用：`HarnessSpec.default()` 内置工具 + 内存会话 + 环境变量里的 provider
 * - 可定制：每个组件都是接口，`with*` 换掉任意一个
 * - 无隐藏状态：派生不改共享组件（provider 走叠加表、工具表走派生视图、模型表走副本）
 *
 * 每个 `with*` 参数与 [AgentRuntime] 能接受的组件一一对应，没有第二套抽象。
 */
public class HarnessSpec {
    /** 工具表（根表；run 作用域叠加用 [ToolRegistry.derived]） */
    public let tools: ToolRegistry
    /** Provider 注册表（宿主共享，只读使用；本 spec 自己的注册走叠加表） */
    public let providers: ProviderRegistry
    /** 会话存储 */
    public let store: SessionStore
    /** 信任表（闸门默认从它取状态） */
    public let trust: TrustManager
    /**
     * 信任判定闸门：决定「这一次工具调用该不该放行」。
     *
     * None = 用 [pathTrustGate] 绑定本 spec 的 [trust]（等价于改动前的行为）。
     * 宿主想换策略时注入自己的 `TrustGate`（单方法无状态 → 函数类型，不必写类）。
     */
    public let trustGate: Option<TrustGate>
    /** Skill 注册表 */
    public let skills: SkillRegistry
    /** Agent 配置注册表 */
    public let agents: AgentRegistry
    /** MCP 连接管理 */
    public let mcp: McpManager
    /** 横切钩子（注册序 = 执行序） */
    public let hooks: ArrayList<Hook>
    /** 提问通道：审批 / 选择 / 表单。None = 无交互通道（提问按取消处理） */
    public let ask: Option<AskFn>
    /** 模型 → 上下文窗口查表 */
    public let models: ModelContextRegistry
    /** 请求级 Provider 中间件（先注入者最外层） */
    public let middlewares: ArrayList<ProviderMiddleware>
    /** 系统提示段贡献者 */
    public let contributors: ArrayList<PromptSegmentContributor>
    /**
     * 上下文压缩策略（判定 + 改写历史）。
     *
     * None = 用 [BasicCompactor]（摘要 + 切点替换，等价于改动前的行为）。
     * 换策略时注入自己的实现：产物不该为压不压、怎么压写死在内核里。
     */
    public let compactor: ?Compactor
    /**
     * 循环工厂：决定「用哪个 AgentLoop 实现」。
     *
     * None = 用 [AgentRuntime]（默认实现）。宿主换循环时注入自己的工厂，
     * 这样不必改动散落在各处的构造点。
     */
    public let loopFactory: ?AgentLoopFactory
    /**
     * 生命周期状态持有者（`idle`/`running`）。
     *
     * **必须由宿主在多个 runtime 之间共享**才有意义：runtime 是 per-run 创建的，
     * 它自己记不住 `Idle`。None = 每个 runtime 自建一个（此时状态不跨 run，仅供单次观测）。
     */
    public let statusRegistry: ?AgentStatusRegistry
    /** 进程级事件总线（None = 不发布） */
    public let eventBus: ?EventBus
    /**
     * 宿主显式开启的协议能力（默认全关 = conservative）。
     *
     * 生效值还要与 provider 自报能力取交集（只能收窄）：宿主说支持、端点不支持时仍按不支持处理。
     */
    public let protocolCapabilities: ToolProtocolCapabilities
    /** 显式兼容开关：把历史中的中途 SystemMessage 文本折入开头 system（默认关闭，开启后留痕） */
    public let downgradeMidSystem: Bool
    /** 工具暴露策略（None = 全部 Eager；只有宿主显式设置且协议允许 deferred 时才生效） */
    public let toolExposure: Option<ToolExposurePolicy>
    /** 动态尾部上下文提供者（默认 None；仅 midSystemMessages 生效时注入） */
    public let dynamicContext: Option<DynamicContextFn>
    /** 可选的共享缓存统计（默认 None = 不统计） */
    public let cacheStats: Option<CacheStatsRegistry>
    // provider 叠加表：注册表是宿主共享的（且是外部类型、没有派生语义），
    // 衍生 spec 不该往里写 —— 叠加只属于这份 spec，查找时优先于注册表
    let providerOverlay: HashMap<String, Provider>

    public init(
        tools!: ToolRegistry = ToolRegistry(),
        providers!: ProviderRegistry = ProviderRegistry(),
        store!: SessionStore = MemorySessionStore(),
        trust!: TrustManager = TrustManager(),
        trustGate!: Option<TrustGate> = None,
        skills!: SkillRegistry = SkillRegistry(),
        agents!: AgentRegistry = AgentRegistry(),
        mcp!: McpManager = McpManager(),
        hooks!: ArrayList<Hook> = ArrayList<Hook>(),
        ask!: Option<AskFn> = None,
        models!: ModelContextRegistry = ModelContextRegistry(),
        middlewares!: ArrayList<ProviderMiddleware> = ArrayList<ProviderMiddleware>(),
        contributors!: ArrayList<PromptSegmentContributor> = ArrayList<PromptSegmentContributor>(),
        compactor!: ?Compactor = None,
        loopFactory!: ?AgentLoopFactory = None,
        statusRegistry!: ?AgentStatusRegistry = None,
        eventBus!: ?EventBus = None,
        protocolCapabilities!: ToolProtocolCapabilities = ToolProtocolCapabilities(),
        downgradeMidSystem!: Bool = false,
        toolExposure!: Option<ToolExposurePolicy> = None,
        dynamicContext!: Option<DynamicContextFn> = None,
        cacheStats!: Option<CacheStatsRegistry> = None
    ) {
        this.tools = tools
        this.providers = providers
        this.store = store
        this.trust = trust
        this.trustGate = trustGate
        this.skills = skills
        this.agents = agents
        this.mcp = mcp
        this.hooks = hooks
        this.ask = ask
        this.models = models
        this.middlewares = middlewares
        this.contributors = contributors
        this.compactor = compactor
        this.loopFactory = loopFactory
        this.statusRegistry = statusRegistry
        this.eventBus = eventBus
        this.protocolCapabilities = protocolCapabilities
        this.downgradeMidSystem = downgradeMidSystem
        this.toolExposure = toolExposure
        this.dynamicContext = dynamicContext
        this.cacheStats = cacheStats
        this.providerOverlay = HashMap<String, Provider>()
    }

    // 派生专用：以 from 为底，只覆盖显式给出的那些（None = 保持原样）
    private init(from: HarnessSpec,
        tools!: ?ToolRegistry = None,
        providers!: ?ProviderRegistry = None,
        store!: ?SessionStore = None,
        trust!: ?TrustManager = None,
        trustGate!: ?Option<TrustGate> = None,
        skills!: ?SkillRegistry = None,
        agents!: ?AgentRegistry = None,
        mcp!: ?McpManager = None,
        hooks!: ?ArrayList<Hook> = None,
        ask!: ?Option<AskFn> = None,
        models!: ?ModelContextRegistry = None,
        middlewares!: ?ArrayList<ProviderMiddleware> = None,
        contributors!: ?ArrayList<PromptSegmentContributor> = None,
        compactor!: ?Option<Compactor> = None,
        loopFactory!: ?Option<AgentLoopFactory> = None,
        statusRegistry!: ?Option<AgentStatusRegistry> = None,
        protocolCapabilities!: ?ToolProtocolCapabilities = None,
        downgradeMidSystem!: ?Bool = None,
        toolExposure!: ?Option<ToolExposurePolicy> = None,
        dynamicContext!: ?Option<DynamicContextFn> = None,
        cacheStats!: ?Option<CacheStatsRegistry> = None,
        overlay!: ?HashMap<String, Provider> = None
    ) {
        this.tools = match (tools) { case Some(v) => v; case None => from.tools }
        this.providers = match (providers) { case Some(v) => v; case None => from.providers }
        this.store = match (store) { case Some(v) => v; case None => from.store }
        this.trust = match (trust) { case Some(v) => v; case None => from.trust }
        this.trustGate = match (trustGate) { case Some(v) => v; case None => from.trustGate }
        this.skills = match (skills) { case Some(v) => v; case None => from.skills }
        this.agents = match (agents) { case Some(v) => v; case None => from.agents }
        this.mcp = match (mcp) { case Some(v) => v; case None => from.mcp }
        this.hooks = match (hooks) { case Some(v) => v; case None => from.hooks }
        this.ask = match (ask) { case Some(v) => v; case None => from.ask }
        this.models = match (models) { case Some(v) => v; case None => from.models }
        this.middlewares = match (middlewares) { case Some(v) => v; case None => from.middlewares }
        this.contributors = match (contributors) { case Some(v) => v; case None => from.contributors }
        this.compactor = match (compactor) { case Some(v) => v; case None => from.compactor }
        this.loopFactory = match (loopFactory) { case Some(v) => v; case None => from.loopFactory }
        this.statusRegistry = match (statusRegistry) { case Some(v) => v; case None => from.statusRegistry }
        this.eventBus = from.eventBus
        this.protocolCapabilities = match (protocolCapabilities) {
            case Some(v) => v
            case None => from.protocolCapabilities
        }
        this.downgradeMidSystem = match (downgradeMidSystem) {
            case Some(v) => v
            case None => from.downgradeMidSystem
        }
        this.toolExposure = match (toolExposure) {
            case Some(v) => v
            case None => from.toolExposure
        }
        this.dynamicContext = match (dynamicContext) {
            case Some(v) => v
            case None => from.dynamicContext
        }
        this.cacheStats = match (cacheStats) {
            case Some(v) => v
            case None => from.cacheStats
        }
        this.providerOverlay = match (overlay) { case Some(v) => v; case None => from.providerOverlay }
    }

    /**
     * 开箱即用装配：内置工具 + 内存会话 + 默认模型表，
     * 环境里配了 `OPENAI_API_KEY` 就顺手接一个名为 `default` 的 provider。
     */
    public static func default(): HarnessSpec {
        withEnvProvider(withBuiltinTools(HarnessSpec()))
    }

    /**
     * 给装配束配上内置工具集。
     *
     * 技能入口与「按需加载 MCP」绑定的是**本装配束**的技能表 / MCP 管理器，
     * 所以要在组件定下来之后再调（宿主自带存储、配置化 provider 时走这条，
     * 而不是用 [default] 临时造一套组件再换掉）。
     */
    public static func withBuiltinTools(spec: HarnessSpec): HarnessSpec {
        registerBuiltinTools(spec.tools, spec.skills, spec.mcp)
        spec
    }

    /** 环境里配了 `OPENAI_API_KEY` 就挂一个名为 `default` 的 provider；没配则原样返回 */
    public static func withEnvProvider(spec: HarnessSpec): HarnessSpec {
        let key = match (getVariable("OPENAI_API_KEY")) { case Some(v) => v; case None => "" }
        if (key == "") {
            return spec
        }
        let baseURL = match (getVariable("OPENAI_BASE_URL")) {
            case Some(v) => v
            case None => "https://api.openai.com/v1"
        }
        spec.withProvider("default", OpenAIProvider("default", baseURL, key,
            ensureUserAgent(ArrayList<String>(), AtelierUserAgent)))
    }

    /** 测试/嵌入用的最小装配：内存会话 + 指定 provider，工具表为空 */
    public static func forTests(provider: Provider, name!: String = "default"): HarnessSpec {
        HarnessSpec(store: MemorySessionStore()).withProvider(name, provider)
    }

    // ---------- 派生 ----------

    /** 追加一个 provider（同名覆盖；写在叠加表里，不动宿主共享的注册表） */
    public func withProvider(name: String, p: Provider): HarnessSpec {
        let overlay = HashMap<String, Provider>()
        for (k in this.providerOverlay.keys()) {
            overlay[k] = this.providerOverlay[k]
        }
        overlay[name] = p
        HarnessSpec(this, overlay: overlay)
    }

    public func withStore(s: SessionStore): HarnessSpec {
        HarnessSpec(this, store: s)
    }

    public func withTrust(t: TrustManager): HarnessSpec {
        HarnessSpec(this, trust: t)
    }

    /**
     * 换信任判定闸门（决定「这一次工具调用该不该放行」）。
     *
     * 单方法、无状态的策略用 lambda 即可：
     *
     * ```
     * spec.withTrustGate({ tool, wd, sid =>
     *     if (tool.name() == "bash") { TrustDecision.NeedsApproval } else { TrustDecision.Allowed }
     * })
     * ```
     */
    public func withTrustGate(g: TrustGate): HarnessSpec {
        HarnessSpec(this, trustGate: Some(g))
    }

    /**
     * 换压缩策略（判定 + 改写历史）。
     *
     * 压缩不是横切关注点，而是可替换的核心能力：注入的实现决定「压不压、怎么压」，
     * 而事务括弧、会话级互斥、台账留痕仍由运行时统一保证（见 [Compactor] 的契约）。
     */
    public func withCompactor(c: Compactor): HarnessSpec {
        HarnessSpec(this, compactor: Some(c))
    }

    /**
     * 共享生命周期状态持有者。
     *
     * 宿主应当**一份装配只设一个**：runtime 每次 run 新建，状态要跨 run 才看得到 `Idle`。
     */
    public func withStatusRegistry(r: AgentStatusRegistry): HarnessSpec {
        HarnessSpec(this, statusRegistry: Some(r))
    }

    /**
     * 换循环实现（绕开散落在各处的 `AgentRuntime(...)` 构造点）。
     */
    public func withLoopFactory(f: AgentLoopFactory): HarnessSpec {
        HarnessSpec(this, loopFactory: Some(f))
    }

    /**
     * 按装配束造一个 loop：注入了工厂就用它，否则用默认的 [AgentRuntime]。
     *
     * **新代码应走这里**，不要直接 `AgentRuntime(spec, cfg)`——后者会让"换循环"
     * 又变成逐个改调用点。
     */
    public func createLoop(config: AgentConfig,
        sessionEnv!: SessionEnvironment = SessionEnvironment()): AgentLoop {
        match (this.loopFactory) {
            case Some(f) => f(this, config)
            case None => AgentRuntime(this, config, sessionEnv: sessionEnv)
        }
    }

    /**
     * 解析出生效的压缩策略：显式注入的优先，否则用 [BasicCompactor]（= 改动前行为）。
     */
    public func resolvedCompactor(): Compactor {
        match (this.compactor) {
            case Some(c) => c
            case None => BasicCompactor()
        }
    }

    /**
     * 解析出**生效**的闸门：显式注入的优先，否则绑定本 spec 的 [trust]（= 改动前行为）。
     *
     * runtime 在每次判定时调它，因此「没注入」与「注入默认」走同一条路径 ——
     * 不存在"两条判定路径"这种分叉。
     */
    public func resolvedTrustGate(): TrustGate {
        match (this.trustGate) {
            case Some(g) => g
            case None => pathTrustGate(this.trust)
        }
    }

    public func withSkills(s: SkillRegistry): HarnessSpec {
        HarnessSpec(this, skills: s)
    }

    public func withAgents(a: AgentRegistry): HarnessSpec {
        HarnessSpec(this, agents: a)
    }

    public func withMcp(m: McpManager): HarnessSpec {
        HarnessSpec(this, mcp: m)
    }

    public func withProviders(reg: ProviderRegistry): HarnessSpec {
        HarnessSpec(this, providers: reg)
    }

    /** 换一张（或换一个兜底窗口的）模型表 */
    public func withModels(m: ModelContextRegistry): HarnessSpec {
        HarnessSpec(this, models: m)
    }

    /**
     * 声明**某个端点上的某个模型**的上下文窗口（副本语义，不动共享表）。
     *
     * 这是配置文件里 `[[provider.model]] contextWindow` 的代码对应物（TOML 加载就是调它）。
     * 窗口是 `(provider, model)` 这一对路由的事实、不是 agent 的属性：同名模型走官方端点
     * 和走截断过的代理可以不同，所以按对声明，agent 只负责选这一对。
     */
    public func withModelContext(provider: String, model: String, contextWindow: Int64): HarnessSpec {
        HarnessSpec(this, models: this.models.mergedFor(provider, model, ModelInfo(contextWindow, 0)))
    }

    /** 声明端点上的模型事实（窗口 + 完成预算一起）；窗口是 input+output 的总和，两笔要分开记 */
    public func withModelFacts(provider: String, model: String, info: ModelInfo): HarnessSpec {
        HarnessSpec(this, models: this.models.mergedFor(provider, model, info))
    }

    /** 按模型名全局声明窗口（不分端点；端点层未声明时用它） */
    public func withModelContextByName(model: String, contextWindow: Int64): HarnessSpec {
        HarnessSpec(this, models: this.models.merged(model, ModelInfo(contextWindow, 0)))
    }

    /** 全链路都没声明时的兜底值（窗口 / 完成预算） */
    public func withDefaults(contextWindow: Int64, maxTokens!: Int64 = 4096): HarnessSpec {
        HarnessSpec(this, models: this.models.withDefaults(contextWindow, maxTokens))
    }

    public func withHook(h: Hook): HarnessSpec {
        let hooks = ArrayList<Hook>(this.hooks)
        hooks.add(h)
        HarnessSpec(this, hooks: hooks)
    }

    public func withHooks(hs: ArrayList<Hook>): HarnessSpec {
        HarnessSpec(this, hooks: hs)
    }

    /** 设置提问通道（审批/选择/表单） */
    public func withAsk(f: AskFn): HarnessSpec {
        HarnessSpec(this, ask: Some(f))
    }

    public func withMiddlewares(ms: ArrayList<ProviderMiddleware>): HarnessSpec {
        HarnessSpec(this, middlewares: ms)
    }

    public func withContributors(cs: ArrayList<PromptSegmentContributor>): HarnessSpec {
        HarnessSpec(this, contributors: cs)
    }

    /** 挂上进程级事件总线（审计/监控；不传 = 不发布） */
    public func withEventBus(bus: EventBus): HarnessSpec {
        HarnessSpec(tools: this.tools, providers: this.providers, store: this.store,
            trust: this.trust, skills: this.skills, agents: this.agents, mcp: this.mcp,
            hooks: this.hooks, ask: this.ask, models: this.models,
            middlewares: this.middlewares, contributors: this.contributors,
            eventBus: Some(bus), protocolCapabilities: this.protocolCapabilities,
            downgradeMidSystem: this.downgradeMidSystem, toolExposure: this.toolExposure,
            dynamicContext: this.dynamicContext, cacheStats: this.cacheStats)
            .withProviderOverlay(this.providerOverlay)
    }

    // 叠加表是内部状态，派生时原样带走（withEventBus 走公开构造，需要补一次）
    private func withProviderOverlay(overlay: HashMap<String, Provider>): HarnessSpec {
        HarnessSpec(this, overlay: overlay)
    }

    /**
     * 宿主显式开启协议能力（默认全关）。
     *
     * 开启只表示「宿主确认可以尝试」；实际生效仍与 provider.toolCapabilities(model) 取交集，
     * 端点不支持时按不支持处理并明确报错。
     */
    public func withProtocolCapabilities(caps: ToolProtocolCapabilities): HarnessSpec {
        HarnessSpec(this, protocolCapabilities: Some(caps))
    }

    /**
     * 显式兼容开关：历史里出现中途 SystemMessage 但当前端点不支持时，默认明确失败；
     * 开启后把纯文本中途 system 折入请求开头 system，并在日志留痕。
     */
    public func withMidSystemDowngrade(enabled: Bool): HarnessSpec {
        HarnessSpec(this, downgradeMidSystem: Some(enabled))
    }

    /**
     * 设置工具暴露策略（默认全部 Eager）。
     *
     * 只有同时开启协议能力 `deferredTools` 且 provider 自报支持时，Deferred 工具才会在
     * 请求 tools 里带 `deferLoading = true`；否则仍按 Eager 发送。
     */
    public func withToolExposure(policy: ToolExposurePolicy): HarnessSpec {
        HarnessSpec(this, toolExposure: Some(Some(policy)))
    }

    /** 按工具名/前缀模式（`prefix_*`）标记 Deferred（其余 Eager） */
    public func withDeferredTools(names: ArrayList<String>): HarnessSpec {
        let patterns = ArrayList<String>(names)
        let policy: ToolExposurePolicy = { t =>
            let n = t.name()
            var matched = false
            for (p in patterns) {
                if (p == n) { matched = true; break }
                if (p.endsWith("*")) {
                    let prefix = p[0..p.size - 1]
                    if (n.startsWith(prefix)) { matched = true; break }
                }
            }
            if (matched) { ToolExposure.Deferred } else { ToolExposure.Eager }
        }
        HarnessSpec(this, toolExposure: Some(Some(policy)))
    }

    /**
     * 设置动态尾部上下文提供者。仅当本次模型生效的 `midSystemMessages` 开启时，
     * 运行时会在一次 run 内把它返回的文本作为历史尾部 SystemMessage 注入一次；
     * 未开启时不注入、不改初始 system 前缀。
     */
    public func withDynamicContext(fn: DynamicContextFn): HarnessSpec {
        HarnessSpec(this, dynamicContext: Some(Some(fn)))
    }

    /** 挂载共享缓存统计（默认不挂载；宿主可跨 run 读取 total/forSession） */
    public func withCacheStats(registry: CacheStatsRegistry): HarnessSpec {
        HarnessSpec(this, cacheStats: Some(Some(registry)))
    }

    /**
     * 追加一个工具到根表（同名覆盖）。
     *
     * 需要**只影响本次 run** 的追加（按请求传入的客户端工具）时，用
     * [withToolsView]，别改共享的根表。
     */
    public func withTool(t: Tool): HarnessSpec {
        this.tools.register(t)
        this
    }

    /**
     * 派生一份「工具表叠加了 overlay」的装配束：run 作用域，根表不动，
     * 派生之后注册进根表的工具（运行中按需加载的 MCP 工具）在视图里照样可见。
     */
    public func withToolsView(overlay: ArrayList<Tool>): HarnessSpec {
        HarnessSpec(this, tools: this.tools.derived(overlay))
    }

    /** 换一整张工具表（子 agent / 隔离回合用各自的工具集） */
    public func withToolRegistry(reg: ToolRegistry): HarnessSpec {
        HarnessSpec(this, tools: reg)
    }

    // ---------- 解析 ----------

    /**
     * 按 agent 配置解析 provider：`config.provider`（缺省 `"default"`）→ 本 spec 的
     * 叠加表 → 宿主注册表。都没有时**明确报错**，不静默退化成某个默认端点。
     */
    public func resolveProvider(cfg: AgentConfig): Provider {
        let name = providerNameOf(cfg)
        match (this.providerNamed(name)) {
            case Some(p) => p
            case None => throw Exception("no provider named '${name}': register one with HarnessSpec.withProvider(...)")
        }
    }

    /**
     * 解析某端点某模型的**事实**（窗口 + 完成预算），逐层填、按字段取先声明的：
     *
     * 1. 宿主显式声明：[models] 的端点层（`[[provider.model]]`）→ 模型名层
     * 2. provider 自报：[Provider.modelInfo]（默认实现查 llm_api 的内置目录）
     * 3. 兜底：装配束的默认窗口 / 默认完成预算（此时 `declared = false`，调用方应留痕）
     *
     * 逐层"填空"而不是整条覆盖：只声明了窗口的配置，完成预算仍能从 provider 那层拿到。
     */
    public func resolveModelInfo(providerName: String, model: String): ResolvedModelInfo {
        var window = 0
        var maxTokens = 0
        var declared = false
        let sources = ArrayList<Option<ModelInfo>>()
        sources.add(this.models.infoFor(providerName, model))
        sources.add(this.models.info(model))
        match (this.providerNamed(providerName)) {
            case Some(p) => sources.add(p.modelInfo(model))
            case None => ()
        }
        for (src in sources) {
            match (src) {
                case Some(info) =>
                    declared = true
                    if (window <= 0 && info.contextWindow > 0) { window = info.contextWindow }
                    if (maxTokens <= 0 && info.maxTokens > 0) { maxTokens = info.maxTokens }
                case None => ()
            }
        }
        if (window <= 0) { window = this.models.defaultContextWindow }
        if (maxTokens <= 0) { maxTokens = this.models.defaultMaxTokens }
        ResolvedModelInfo(ModelInfo(window, maxTokens), declared)
    }

    // 按名找 provider（叠加表优先）；找不到返回 None（调用方决定报错还是跳过）
    private func providerNamed(name: String): Option<Provider> {
        match (this.providerOverlay.get(name)) {
            case Some(p) => Some(p)
            case None => this.providers.get(name)
        }
    }

    private static func registerBuiltinTools(tools: ToolRegistry, skills: SkillRegistry, mcp: McpManager): Unit {
        tools.register(ReadFileTool())
        tools.register(WriteFileTool())
        tools.register(EditFileTool())
        tools.register(BashTool())
        tools.register(GrepTool())
        tools.register(GlobTool())
        tools.register(TodoTool())
        tools.register(AskUserTool())
        tools.register(UseSkillsTool(skills))
        tools.register(LoadMcpToolsetTool(mcp, tools))
    }
}

/**
 * 便利层：拿一个装配束就能跑。
 *
 * ```cangjie
 * let h = Harness.open(HarnessSpec.default())     // 或 fromToml(...) 的装配束
 * println(h.run("你好"))
 * h.close()
 * ```
 *
 * 需要细粒度控制（会话 id、事件流、取消、子 Agent）时下钻到 [AgentRuntime]，
 * 两者用的是同一份装配束 —— 这里没有任何"另一套配置"。
 */
public class Harness {
    private let spec: HarnessSpec
    private let log = getGlobalLogger([("name", "atelier.harness")])

    public init(spec: HarnessSpec) {
        this.spec = spec
    }

    public static func open(spec: HarnessSpec): Harness {
        Harness(spec)
    }

    /** 零配置入口：内置工具 + 内存会话 + 环境变量 provider */
    public static func open(): Harness {
        Harness(HarnessSpec.default())
    }

    public func components(): HarnessSpec {
        this.spec
    }

    /** 取 agent 配置：注册表里没有该名字时用默认配置（零配置也能跑） */
    public func configOf(agent: String): AgentConfig {
        match (this.spec.agents.get(agent)) {
            case Some(c) => c
            case None => AgentConfig.default()
        }
    }

    public func runtimeOf(cfg: AgentConfig): AgentLoop {
        this.spec.createLoop(cfg)
    }

    public func runtime(agent: String): AgentLoop {
        this.runtimeOf(this.configOf(agent))
    }

    /** 会话 id 显式给出的一次运行（会话由调用方负责持久化，与 AgentRuntime 口径一致） */
    public func stream(agent: String, sessionId: String, msgs: ArrayList<Message>): EventStream<AgentEvent, ArrayList<Message>> {
        this.runtime(agent).chatWithSessionId(sessionId, msgs, SessionEnvironment())
    }

    public func run(agent: String, prompt: String): String {
        let msgs = ArrayList<Message>()
        msgs.add(UserMessage(ContentList.ofText(prompt), 0))
        lastAssistantTextOf(this.runtime(agent).chat(msgs).result())
    }

    public func run(prompt: String): String {
        this.run("default", prompt)
    }

    /** 收尾：会话存储落盘 + MCP 连接关闭（两个都失败不互相影响） */
    public func close(): Unit {
        try {
            this.spec.store.close()
        } catch (e: Exception) {
            this.log.warn("session store close failed: ${e.toString()}", Array<Attr>())
        }
        try {
            this.spec.mcp.closeAll()
        } catch (e: Exception) {
            this.log.warn("mcp close failed: ${e.toString()}", Array<Attr>())
        }
    }
}

/**
 * 解析后的模型事实：数值 + 「是不是没人知道、只能兜底」（`declared = false`）。
 *
 * 后者用作留痕判据：静默按兜底值走，表现为"模型聊着聊着忘了前面"/"输出被莫名截断"，
 * 而调用方看不到任何线索。
 */
public struct ResolvedModelInfo {
    public let info: ModelInfo
    public let declared: Bool
    public init(info: ModelInfo, declared: Bool) {
        this.info = info
        this.declared = declared
    }
}

// agent 配置声明的 provider 名（缺省 default）
public func providerNameOf(cfg: AgentConfig): String {
    match (cfg.provider) {
        case Some(v) => v
        case None => "default"
    }
}

// 最后一条助手消息的纯文本（一次性运行的返回值）
func lastAssistantTextOf(msgs: ArrayList<Message>): String {
    var i = msgs.size - 1
    while (i >= 0) {
        match (msgs[Int64(i)]) {
            case am: AssistantMessage =>
                var text = ""
                for (b in am.content.blocks()) {
                    match (b) {
                        case ContentBlock.TextBlock(t) => text = text + t
                        case _ => ()
                    }
                }
                return text
            case _ => ()
        }
        i--
    }
    ""
}
