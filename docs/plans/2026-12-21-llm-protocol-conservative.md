# atelier LLM 协议兼容修订计划（保守默认）

> 日期：2026-12-21
> 状态：已实施（2026-12-21）
> 范围：`atelier` 对 `llm_api` 新协议能力、图片块、Files API 的适配，以及 atelier 自身的前缀缓存稳定化
> 原则：默认保守、兼容大多数模型；高级能力由宿主显式开启，不在 atelier 内自动启用。

## 1. 背景

`llm_api` 已经增加了：

- `SystemMessage` / `MessageRole.System`
- `ImageFileDataBlock`（`file_data` 内联）
- `ToolReferenceBlock` / `ToolAdditionBlock`
- `ToolSearchCallMessage` / `ToolSearchOutputMessage`
- `OpenAITool.deferLoading` / `kind`
- `Provider.toolCapabilities`、`Provider.filesApiSupport`、`Provider.uploadFile`

这些能力是 `llm_api` 的可选扩展；atelier 是通用 Agent 框架，默认不能假设任意 OpenAI 兼容端点都支持这些扩展。当前 atelier 仍依赖 `llm_api 1.4.3`，需要一次有边界的适配。

## 2. 目标与非目标

### 目标

1. atelier 升级到包含新消息模型的 `llm_api` 后，全量编译、测试通过；
2. 默认行为与升级前一致：开头单 system、工具 eager、不自动上传文件；
3. 新的消息/内容块进入历史后能被正确保存、读取、统计和传递；
4. 对不支持的 provider 有明确边界：要么显式报错，要么在 host 开启降级时安全降级，不能静默丢内容；
5. 图片能力中间件能识别所有图片块形态；
6. 不在 atelier 内引入 DeepSeek 专用缓存特化、延迟工具策略或图片压缩逻辑；
7. 按“前缀缓存 = system + tools + messages 的稳定前缀”审计并收敛 atelier 自身的动态 system 内容。
8. 提供默认关闭的 SDK 增强原语，让宿主能够自行实现延迟工具加载、中途 system 注入、动态尾部上下文、
   缓存观测与图片/Files API 管线；atelier 自身不自动启用。

### 非目标

- 不在 atelier 内做图片压缩（由宿主负责）；
- 不在 atelier 内自动探测 Files API 并上传图片；
- 不默认启用 `defer_loading`、`tool_search`、中途 system、`tool_addition`、`tool_reference`；
- 不在 atelier 内按模型名猜测 DeepSeek 能力并自动切换协议；
- 不引入宿主特定的协议策略或缓存策略。
- 不在 atelier 内默认启用 SDK 增强能力，也不按模型名或端点名自动推断开关。

## 3. 默认策略（核心约定）

atelier 的默认协议策略是 **legacy / conservative**：

| 能力 | 默认 | 说明 |
|---|---|---|
| 开头 system prompt | 保留 | 维持单条开头 system |
| 中途 `SystemMessage` | 关闭 | 不生成；历史中若存在，见第 5 节 |
| 工具 `defer_loading` | 关闭 | 工具全部 eager |
| `tool_search` | 关闭 | 不生成 `tool_search` 工具与消息 |
| `tool_reference` / `tool_addition` | 关闭 | 不在工具结果/中途 system 中生成 |
| `ImageBlock` / `ImageFileBlock` | 保留现有行为 | 由视觉能力中间件判断 |
| `ImageFileDataBlock` | 保留并识别 | 视为图片块，不自动转成 Files API |
| Files API 上传 | 关闭 | 宿主显式调用；atelier 只支持已有的 `file_id` / `file_data` 表达 |
| SDK 增强开关（协议能力/延迟工具/动态尾部/缓存统计） | 关闭 | 宿主显式开启，见 8.5 |

规则：

1. atelier 自己**只生成旧协议形状**；
2. 只有宿主显式传入/开启时，才允许高级块出现在请求里；
3. 未知模型、未知端点一律按保守策略处理；
4. 任何自动能力判断都必须“默认 false，显式 true 才开”。

## 4. 依赖升级与编译兼容

### 4.1 版本顺序

1. `llm_api` 先发一个包含新协议模型/块的版本；
2. atelier 在 `cjpm.toml` 中把 `llm_api` 依赖升到该版本；
3. 按仓库规则，**库内不使用 `[replace]`**；本地开发需要时走工作区/临时装配，不提交 replace；
4. 升级只做依赖与编译适配，不夹带协议行为变化。

### 4.2 编译审计点

升级后先不改变行为，只把所有穷举 `match` 补齐：

- `atelier/src/acp/translator.cj`：`ContentBlock` 文本提取/转换；
- `atelier/src/agent/image_capability_middleware.cj`：图片块识别；
- `atelier/src/context/tokens.cj`：token 估算；
- `atelier/src/agent/session_loop.cj`、`harness.cj`、`agent_tool.cj` 等文本提取；
- `atelier/src/message/*`（re-export 层）与序列化/历史恢复；
- 所有 `MessageRole` 分支：`System` 不能落入默认/未知分支而丢失；
- 新 `ContentBlock` 分支：文本提取、图片识别、token 估算、持久化、ACP 转换都要明确表态。

建议先写一条“新块全量编译清单”测试，避免只修当前报错点。

## 5. 消息与历史的兼容边界

### 5.1 持久化

- `SystemMessage`、`ToolSearchCallMessage`、`ToolSearchOutputMessage` 以及新 `ContentBlock` 必须可序列化/反序列化；
- 旧会话数据没有新字段时行为不变；
- atelier 不因为“当前 provider 不支持”而删除历史里的新块，历史保持可恢复。

### 5.2 请求前的策略

默认策略下，atelier 不主动产生高级块。若历史里已经有高级块：

- **`ImageFileDataBlock` / `ImageFileBlock`**：继续走图片能力中间件；
  - 有视觉能力：按原块发送；
  - 无视觉能力：沿用现有“拒绝/路由到视觉模型”的策略，不静默丢图；
- **`SystemMessage`（中途）**：
  - 若当前协议策略明确允许 mid-system：原样发送；
  - 默认策略不允许：**明确失败**，错误信息指出“历史包含中途 system，当前协议策略为 conservative”；
  - 默认不做隐式降级；宿主可显式开启 `downgrade` 模式，把中途 system 文本折入请求开头 system，
    并在日志/事件中留痕；
- **`ToolReferenceBlock` / `ToolAdditionBlock` / `ToolSearch*`**：
  - 默认策略不允许时同样明确失败；
  - 不静默丢弃，因为丢掉后工具可用性或模型语义会变；
- 未来若需要“兼容大多数模型”的降级模式，必须显式配置，并在日志/事件中留下降级记录。

## 6. 工具与协议能力的边界

atelier 的工具层保持现有形状：

- `Tool` / `ToolRegistry` 不新增默认 deferred 语义；
- 构建 `OpenAITool` 时默认 `kind = "function"`、`deferLoading = false`；
- 不自动生成 `tool_search` 工具或 `ToolSearchCallMessage`；
- `ToolResult` 仍以文本结果为主；`ToolReferenceBlock`/`ToolAdditionBlock` 不作为 atelier 默认工具结果；
- 若未来需要延迟工具，应作为单独的宿主级 opt-in 能力设计，不在本次升级里自动启用。

`Provider.toolCapabilities` 的定位：

- atelier 可以读取它做**诊断/校验**，但不能因为读到能力就自动改变请求形状；
- 是否使用 mid-system/deferred 应由 `HarnessSpec`/宿主策略显式决定；生效能力 = 宿主显式开启 ∩
  provider 自报，只能收窄，不能扩大；
- 默认策略下（宿主全关），capability 只影响“是否允许历史中的高级块通过”，不触发新行为。

## 7. 图片与 Files API

atelier 不承担压缩和上传：

- 压缩由宿主完成；
- Files API 上传由宿主决定并调用；
- atelier 只负责：
  1. 识别 `ImageBlock`、`ImageFileBlock`、`ImageFileDataBlock` 都是图片；
  2. 在历史中保留这些块；
  3. 无视觉能力时走现有中间件策略；
  4. token 估算对图片块给出保守估计，不把图片当文本漏算。

新增 `ImageFileDataBlock` 需要补：

- `image_capability_middleware` 的图片识别测试；
- session 持久化 roundtrip；
- token 估算测试；
- 文本提取（应忽略图片，只取文本）；
- ACP 转换（至少不崩溃；是否转成附件由后续讨论）。

## 8. 前缀缓存审计（atelier 自身）

> atelier 走自己的 `ContextBuilder` / `SystemPromptBuilder`；本节只处理 atelier 的 system 前缀稳定性。

### 8.1 口径

前缀缓存 = `system + tools + messages` 的稳定前缀。任何进入 system 的每轮变化内容，都会把
它后面的全部消息历史缓存打掉；工具集合变化则直接改变 tools 前缀。

### 8.2 已确认风险（按优先级）

| 优先级 | 位置 | 现象 | 建议 |
|---|---|---|---|
| 高 | `src/context/system_prompt_builder.cj` 的 `buildMcpCatalog()` | `[可用 MCP 服务]` 带 `[已加载]` 状态；`load_mcp_toolset` 激活服务、`mcpCooldownTurns` 冷却后状态变化，system 每次 run 重拼就变 | MCP 目录只保留稳定描述；激活状态移到动态消息/工具结果，目录本身保持稳定 |
| 高 | `server/src/ag_ui_handler.cj` 的 `AgUiInstructionsContributor` | 每次请求返回新的 `input` 指令，但没有覆写 `stability()`，默认 `Stable`；它排在动态段前面，后面 MCP/Skill 目录全被打掉 | 覆写为 `Dynamic`，或把动态指令放到稳定段之后；这是标记错误，不是普通动态内容 |
| 中 | PTC 模式 | `toolPresentation = ptc/both` 时每轮拼 `baseSystemText + "\n\n" + PtcSdkRenderer.render(visible)`；`visible` 随 MCP 激活/冷却变化 | 默认 `Native`；开启 PTC 时把 SDK 段移出 system，或明确接受 PTC 模式的缓存失效 |
| 中 | `[Session Context]` / `env.context` | `env.context` 是 `HashMap`，迭代顺序不保证稳定；`SystemPromptBuilder.build()` 当前顺序是 `systemPrompt → skills → AGENTS.md → [Session Context] → Stable contributors → Dynamic contributors → MCP 目录 → Skill 目录` | 固定排序（如按 key 排序）或改有序结构；动态值不要插在稳定段前面。ACP/A2A 目前传空 context，实际影响较小，但属于设计隐患 |
| 中 | `resolveVisibleTools()` | 已按名字稳定排序，但每轮重算；MCP 激活/冷却会改变工具集合，工具定义若在缓存前缀里会失效 | 保留稳定排序；工具集合变化本身无法靠排序消除，需在文档/日志中明确；不要把易变工具状态塞进 system |
| 低/预期 | 压缩、`archive_history`、`/clear`、`ensureToolCallResults()`、`requestMessages()`、`beforeTurn` hook、AGENTS.md/Skill/systemPrompt 配置变化 | 历史或配置被改写，缓存必然失效 | 属于预期成本，不强行优化；保留可观测日志 |
| 非缓存 | `[Project Rules]` 只读 `env.directory/AGENTS.md`，不是被读文件所在目录；`run`/TUI 可能是空环境 | 项目规则可能不生效 | 单独排期，不与缓存修复混在一起 |

### 8.3 兼容性边界

- atelier 通过 `ChatRequest.systemPrompt` 独立通道传 system，provider 自己映射成一条开头
  system 或 Anthropic 顶级 system；当前没有在历史里反复插 system 消息；
- 真正的问题是**单一 systemPrompt 字符串里混入每轮变化的内容**，不是 system 消息数量；不要用“拆成多条
  system”来修缓存；
- 默认 conservative 策略下不新增多 system / 中途 system，避免 OpenAI 兼容端点行为差异。

### 8.4 本次不做

- 不把面板摘要、动态尾部或缓存统计作为 atelier 的默认能力引入；SDK 只提供默认关闭的可选原语（见 8.5）；
- 不新增 DeepSeek 专用缓存阈值或自动压缩策略；
- 不因缓存改造改变 MCP/PTC/AG-UI 的语义；先做稳定化和标记修正。

## 8.5 SDK 增强（opt-in，默认关闭）

> 目的：atelier 不内置模型特化策略，但向 SDK 宿主提供通用的协议与观测原语，使宿主能够自行实现
> 延迟工具加载、中途 system 注入、动态尾部上下文、前缀缓存观测和图片/Files API 管线。
> 所有开关默认关闭；未开启时行为与升级前一致。

### 8.5.1 协议能力门控

- `HarnessSpec` 增加协议能力配置入口（`withProtocolCapabilities` 或等价方法），能力项与 `llm_api`
  的 `ToolProtocolCapabilities` 对齐：`midSystemMessages`、`deferredTools`、`toolReferences`、
  `toolSearch`、`reasoningReplay`。
- 默认值为全 `false`。生效值按 `宿主显式开启 ∩ provider.toolCapabilities(model)` 计算，
  **只能收窄，不能扩大**；provider 未实现或返回全关时一律按不支持处理。
- 需要配置化宿主时，在 TOML 的 agent/provider 配置中提供同样的显式开关，缺省关闭；
  不按模型名、端点名自动推断或自动切换。
- 未开启对应能力时，atelier 不生成该能力对应的消息/块；历史中已有的高级块按第 5 节策略处理。

### 8.5.2 延迟工具加载（SDK 原语）

- **声明**：宿主通过 `HarnessSpec` 上的工具暴露策略（如 `withToolExposure` / `withDeferredTools`）
  或工具自身的可选声明，把工具标为 `Deferred`；默认 `Eager`。只有同时开启 `deferredTools`
  时才在请求的 `tools` 中输出 `deferLoading = true`。
- **激活信号**：`ToolResult` 增加可选的已激活工具列表（如 `activatedTools: ArrayList<String>`，
  默认空）。工具执行成功后用它告诉运行时哪些延迟工具已激活；`load_mcp_toolset` 在 SDK 模式下
  填充该字段，其默认 eager 行为不变。
- **写历史**：运行时按生效能力把激活结果写进历史：
  - 有 `midSystemMessages`：追加一条只含 `ToolAdditionBlock` 的 `SystemMessage`；
  - 有 `toolReferences`：在对应工具结果内容中追加 `ToolReferenceBlock`；
  - 两者都无：保持旧行为（动态注册/下一轮可见），不生成高级块，也不静默丢弃激活信息。
- **run 内冻结**：在延迟加载模式开启时，同一 run 的 tools 定义列表（含 `deferLoading` 标记）
  只在 run 开始时计算一次，激活只改历史，不改 tools 前缀；工具按名字稳定排序。
  默认 conservative 模式不做这项冻结（MCP 激活/冷却仍按现有语义改变可见工具集合）。
- **不自动开启**：atelier 不自动把 MCP 工具标成 deferred，不自动生成 `tool_search` 工具或
  `ToolSearch*` 消息；`toolSearch` 能力位先只做门控与透传，需要时再单独设计自动检索路径。

### 8.5.3 中途 system 与动态尾部上下文

- 宿主可通过可选的上下文贡献者（如 `HarnessSpec.withDynamicContext(...)`）在每次请求的
  历史尾部追加动态内容；只有在 `midSystemMessages` 生效时才生成 `SystemMessage`，
  默认不生成、不改初始 system 前缀。
- 贡献者返回内容必须确定、可序列化；运行时在 run 内只注入一次，避免重复追加。
- 无 mid-system 能力时，宿主仍可走现有 `beforeTurn` 钩子或把动态内容放进最后一条用户消息副本；
  atelier 不自动把动态内容塞进 system。
- 中途 system 的 `downgrade` 模式作为显式兼容开关：默认关闭，开启后按第 5.2 节处理并留痕。

### 8.5.4 缓存观测

- 提供可选的共享缓存统计（如 `CacheStatsRegistry`，由 `HarnessSpec.withCacheStats(...)` 挂载），
  从每次响应的 `TokenUsage` 累加 `cacheReadTokens`、`inputTokens` 与请求数，按 session 和总计可读；
  默认不挂载、不产生额外状态。
- 统计只读、不改变请求；宿主可据此实现面板、日志或告警。
- 运行时自身不实现缓存阈值、自动压缩或模型专用策略。

### 8.5.5 图片与 Files API 扩展点

- atelier 不内置压缩、Files API 探测或自动上传；SDK 提供的是扩展点：
  - `ProviderMiddleware` 可以在请求发出前重写消息/内容块（压缩图片、调用
    `Provider.filesApiSupport()` / `uploadFile()`、把内联图片换成 `ImageFileBlock` 等），
    失败或能力未知时由宿主回退；
  - `llm_api` 的图片尺寸/token 辅助函数可供宿主使用，atelier 只负责识别和保留所有图片块形态。
- 文档给出一个宿主中间件示例，并补测试确认：中间件改写后的图片块能被持久化、token 估算、
  ACP 转换和图片能力中间件正确处理；atelier 自身不自动启用。

## 9. 实施阶段

### P0：依赖与编译兼容（零行为变化）

- 升级 `llm_api` 依赖；
- 修所有新块/新角色的穷举匹配；
- 补新块序列化、token、图片识别基础测试；
- 全量测试通过，默认行为与升级前一致。

### P1：保守策略与历史边界

- 定义 atelier 的协议策略类型（默认 conservative）；
- 对历史中的高级块做显式策略检查；
- 错误信息可定位到消息/块类型；
- 增加“旧模型遇到高级块”的兼容测试。

### P1.5：atelier 前缀缓存稳定化（优先于可选协议能力）

- `buildMcpCatalog()` 去掉 `[已加载]` 状态，激活状态改走动态消息/工具结果；
- `AgUiInstructionsContributor` 标为 `Dynamic` 或后置；
- PTC SDK 段移出 system，或明确记录 PTC 模式接受缓存失效；
- `[Session Context]` 固定排序，避免 HashMap 迭代顺序影响前缀；
- 确认 `resolveVisibleTools()` 排序稳定并补测试；

### P2：可选宿主能力（不默认开启）

- 在 `HarnessSpec` 增加协议能力开关（与 `llm_api` 能力项对齐，默认全关，取交集）；
- 工具延迟加载原语：工具暴露策略、`ToolResult.activatedTools`、`ToolAdditionBlock` /
  `ToolReferenceBlock` 写历史、延迟模式下的 run 内工具前缀冻结；
- `load_mcp_toolset` 在延迟模式下填充激活结果，默认 eager 行为不变；
- 动态尾部上下文贡献者（仅 mid-system 生效时注入，run 内一次）；
- 可选的共享 `CacheStatsRegistry`；
- 显式 `downgrade` 兼容开关；
- `toolSearch` 能力位仅门控/透传，不自动生成工具与消息；
- 补齐 opt-in 与默认关闭两组测试，更新文档。

### P3：图片/Files API 细化（按需）

- 评估 `ImageFileDataBlock` 在 ACP/多模态事件里的展示；
- 评估是否需要在 atelier 内提供通用的图片目标/估算辅助；
- 为宿主中间件补文档示例与测试（压缩、Files API 上传/回退），保持默认不启用；
- 不在 atelier 内做自动压缩、自动上传或自动 Files API 探测。

## 10. 验证清单

- atelier 全量测试通过；
- 旧会话数据加载行为不变；
- 新块 roundtrip：`SystemMessage`、`ToolReferenceBlock`、`ToolAdditionBlock`、`ImageFileDataBlock`、`ToolSearch*`；
- 默认请求仍只有开头 system、工具 eager、无 `defer_loading`、无 `tool_search`；
- 图片中间件识别所有图片块形态；
- 不支持高级块的 provider 得到明确错误，不静默丢消息；
- `ContextBuilder`/token 估算不会因新块崩溃或漏算；
- `load_mcp_toolset` / MCP 冷却前后 `buildMcpCatalog()` 的稳定部分逐字节一致；
- AG-UI 动态指令不会把后续稳定段标成 Stable；
- `[Session Context]` 的键顺序固定；
- PTC 模式若仍把 SDK 段放 system，文档明确记录缓存失效，不静默声称稳定；
- SDK 开关默认全关时请求形状与升级前一致；
- 显式开启 mid-system + deferred 后，tools 含 `deferLoading`、run 内冻结，激活只追加
  `ToolAdditionBlock` / `ToolReferenceBlock` 且不重复；
- 生效能力取宿主开关与 provider 能力的交集，provider 不支持时明确失败；
- 显式开启 `downgrade` 才降级并留痕；
- 共享缓存统计按 `TokenUsage` 正确累加；
- 动态尾部上下文只在 mid-system 开启时注入且 run 内一次；
- 文档更新 `providers.md`、`messages.md`、`design.md` 的相关约定。

## 11. 已确认决策

1. 默认策略遇到历史中的中途 `SystemMessage`：**默认明确失败**；提供显式 `downgrade` 兼容模式，默认关闭并留痕。
2. `HarnessSpec` 提供协议能力开关：**提供，默认全关**；生效值取宿主开关与 provider 能力的交集，不按模型名自动开启。
3. `ImageFileDataBlock` 在 ACP/事件投影：先保证不崩溃、保留历史；是否转附件后续再定。
4. Files API 上传辅助：不放进 atelier 默认路径，由宿主负责；SDK 以 `ProviderMiddleware` 扩展点支持。
5. “新块编译清单”做成常驻测试。
6. MCP 的 `[已加载]` 状态移出 system 后，通过动态消息/工具结果告知模型，不写回 system。
7. PTC 模式默认 `Native`；开启 PTC 时把 SDK 段移出 system，或明确记录接受缓存失效。
8. `[Session Context]` 固定按 key 排序，保持现有 API 不变。
9. MCP 激活/冷却导致的工具集合变化默认接受；延迟加载模式（SDK opt-in）才冻结 run 内工具前缀。
10. SDK 增强（新增）：提供默认关闭的协议能力、延迟工具加载、动态尾部上下文、缓存统计与图片/Files API 扩展点，宿主显式开启后可使用；atelier 不自动启用或按模型推断。

## 12. 结论

本次修订的核心不是“把 DeepSeek 新协议搬进 atelier”，而是：

> **让 atelier 能安全编译、保存、传递 `llm_api` 的新模型；默认只使用旧协议形状，把高级能力留给宿主显式开启；
> 同时把 atelier 自己 system 提示中的每轮动态内容移出前缀；并提供一组默认关闭的 SDK 原语，
> 让宿主可以按需实现延迟工具、动态尾部上下文、缓存观测与图片/Files API 管线。**

这样对绝大多数 OpenAI 兼容/Anthropic 兼容模型保持兼容，也为有特化策略的宿主留出边界。
