# Provider

Provider 是 LLM 服务适配器，直接对接 REST API。目前支持三种 Provider：

| 类型 | 协议 | 配置 `type` |
|------|------|-------------|
| OpenAI 兼容 | OpenAI Chat API | `"openai"`（默认） |
| Anthropic 兼容 | Anthropic Messages API | `"anthropic"` |
| Ollama | Ollama Chat API | `"ollama"` |

## Provider 接口

```cangjie
interface Provider {
    func name(): String
    func chat(req: ChatRequest): ChatResponse
    func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage>
}
```

## OpenAI 兼容

默认实现，覆盖绝大多数国产模型（DeepSeek、Qwen、GLM 等）。

### 配置

```toml
[[provider]]
name = "default"
type = "openai"
baseURL = "https://api.openai.com/v1"
apiKey = "${OPENAI_API_KEY}"
```

### 环境变量

| 变量 | 说明 | 默认值 |
|------|------|--------|
| `OPENAI_API_KEY` | API Key | — |
| `OPENAI_BASE_URL` | API 地址 | `https://api.openai.com/v1` |
| `OPENAI_MODEL` | 默认模型 | `gpt-4o` |

### 模型示例

| 服务商 | baseURL | 模型名 |
|--------|---------|--------|
| OpenAI | `https://api.openai.com/v1` | `gpt-4o`, `gpt-4o-mini` |
| DeepSeek | `https://api.deepseek.com` | `deepseek-chat`, `deepseek-reasoner` |
| 阿里 Qwen | `https://dashscope.aliyuncs.com/compatible-mode/v1` | `qwen-turbo`, `qwen-max` |
| 硅基流动 | `https://api.siliconflow.cn/v1` | `Qwen/Qwen2.5-72B-Instruct` |

### TLS 校验

默认用**系统 CA** 校验服务端证书（stdx 的 `Default` 模式）。`skipTlsVerify = true` 时该 Provider
不校验证书（`TrustAll`）：

```toml
[[provider]]
name = "default"
type = "openai"
baseURL = "https://api.deepseek.com"
apiKey = "sk-xxx"
skipTlsVerify = true   # 仅在系统 CA 不可得时开启
```

它只解决一类问题：**运行环境取不到系统 CA**，导致任何 https 请求都以 unknown CA 失败。典型场景是
stdx 在 Windows 上拿不到系统证书库；此时换 HTTP、换服务端、重试都无用，因为问题不在对端，而在客户端
找不到可用的信任锚。

代价是放弃中间人防护——API Key 与请求体对任何能劫持连接的一方可见。**优先补信任锚**（把自签证书或
私有 CA 加入系统信任库），确认做不到再用这个开关；它是「环境里没有信任锚」的兜底，不是「https 连不上
就打开」的开关。

### 代码创建

```cangjie
import atelier.provider.*

let provider = OpenAIProvider(
    "default",
    "https://api.openai.com/v1",
    "sk-xxx")
```

## Anthropic 兼容

通过 DeepSeek 等第三方服务商提供的 Anthropic Messages API 接入。

### 配置

```toml
[[provider]]
name = "deepseek-anthropic"
type = "anthropic"
baseURL = "https://api.deepseek.com/anthropic"
apiKey = "${DEEPSEEK_API_KEY}"

[[agent]]
name = "my-agent"
model = "deepseek-v4-flash"
provider = "deepseek-anthropic"
```

### 说明

- 请求格式遵循 [Anthropic Messages API](https://docs.anthropic.com/en/api/messages)
- System prompt 从 messages 提取为顶级 `system` 字段
- 工具调用通过 `content_block_start` + `input_json_delta` 流式传输
- 目前已知 DeepSeek 的 Anthropic 兼容接口可用

### 代码创建

```cangjie
let provider = AnthropicProvider(
    "deepseek-anthropic",
    "https://api.deepseek.com/anthropic",
    "sk-xxx")
```

## Ollama

接入本地 Ollama 服务。

### 配置

```toml
[[provider]]
name = "ollama"
type = "ollama"
baseURL = "http://192.168.3.6:11434"

[[agent]]
name = "local"
model = "qwen3.5:2b"
provider = "ollama"
```

### 说明

- Ollama 使用 NDJSON（非 SSE）作为流式传输格式
- 支持工具调用（需模型支持，如 qwen3.5:2b）
- 不需要 API Key
- 单模型服务，并发请求会排队

### 代码创建

```cangjie
let provider = OllamaProvider(
    "ollama",
    "http://192.168.3.6:11434")
```

## ProviderRegistry

```cangjie
let reg = ProviderRegistry()
reg.register("default", provider)
reg.register("deepseek", deepseekProvider)

match (reg.get("deepseek")) {
    case Some(p) => // 使用
    case None => // 找不到
}
```

`ProviderRegistry.default()` 返回带内置工厂的实例（CLI 默认），空构造 `ProviderRegistry()` 供库集成完全自控。工厂注册与按配置创建见下文「自定义 Provider」。

Agent 通过 `provider` 字段指定使用的 Provider：

```toml
[[agent]]
name = "assistant"
model = "deepseek-chat"
provider = "deepseek"
```

不指定时按 `provider` 名在 registry 中查找。

## 上下文窗口

Atelier 内置 `ModelContextRegistry` 查表：

| 模型 | 上下文窗口 |
|------|-----------|
| gpt-4o / gpt-4o-mini / gpt-4-turbo | 128,000 |
| gpt-4 / gpt-4-32k | 8,192 / 32,768 |
| gpt-3.5-turbo / gpt-3.5-turbo-16k | 16,384 |
| deepseek-chat / deepseek-reasoner | 65,536 |
| deepseek-coder | 16,384 |
| claude-sonnet-4 / claude-3.5-sonnet / claude-3-opus / claude-3-sonnet / claude-3-haiku | 200,000 |
| gemini-1.5-pro / gemini-1.5-flash / gemini-2.0-flash | 1,048,576 |
| qwen-turbo / qwen-plus / qwen-max | 131,072 |
| 未知模型 | 8,192（兜底，可配） |

内置表只认常见模型名 —— 新模型、代理服务截断后的窗口、超长上下文变体都与它不符。
**窗口是模型的属性，声明它比猜它便宜**，按优先级取：

| 优先级 | 来源 | 说明 |
|---|---|---|
| 1 | `[[provider.model]]`（代码 `HarnessSpec.withModelContext` / `withModelFacts`） | 宿主显式声明，端点层 |
| 2 | 按模型名的全局声明（`withModelContextByName`） | 不分端点 |
| 3 | **provider 自报**（`Provider.modelInfo`，默认实现查 llm_api 的 `ModelCatalog`） | 端点自己知道；私有部署/代理截断由它报 |
| 4 | 兜底值（默认窗口 8192 / 完成预算 4096；`HarnessSpec.withDefaults` 可改） | 全链路没人知道时**打一条警告** |

逐层是**填空**（不是整条覆盖）：只声明了窗口，完成预算仍能从下层拿到。

**为什么按 `(provider, model)` 而不是只按模型名**：窗口是端点的事实。同一个 `deepseek-chat`，
官方端点是 64k，经由一个截断过的代理可能就是 32k —— 只按模型名声明，等于让两个端点共用一个数，
必有一个是错的。agent 只负责选这一对，不持有这个事实。

走到兜底值时运行时会在日志里打一条警告（每个 `provider` × 模型一次），提示声明窗口 —— 兜底值偏小会让上下文
**提前被压缩**，表现为"模型聊着聊着忘了前面"，而调用方看不到任何线索。窗口为 0 表示禁用压缩。

**`maxTokens` 为什么也要在这里声明**：`contextWindow` 是 **input + output 的总和**（各家 API 的口径），
完成预算要单独记一笔才能算清"消息能占多少"。压缩策略按 `contextWindow - maxTokens - 余量` 留预算，
否则会在窗口边界上直接撞 400（`maximum context length exceeded`）。agent 侧想覆盖它是另一回事
（那是策略：`AgentConfig.maxOutputTokens`，`0` = 交给模型事实）。

## 自定义 Provider

两种方式：**直接注册实例**（代码内）或**注册工厂**（配置驱动）。

### 方式一：直接注册实例（代码内）

实现 `Provider` 接口即可对接任意 LLM API：

```cangjie
import atelier.provider.*
import atelier.message.*
import atelier.event.EventStream
import std.collection.ArrayList

class MyProvider <: Provider {
    private let name: String
    public init(name: String) { this.name = name }

    public func name(): String { this.name }

    public func chat(req: ChatRequest): ChatResponse {
        // 1. 构建 HTTP 请求体
        // 2. 调用 LLM API
        // 3. 解析为 AssistantMessage
        let msg = AssistantMessage(
            ContentList.ofText("response"),
            req.model, this.name,
            StopReason.EndTurn,
            TokenUsage(0, 0), 0)
        msg
    }

    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        let stream = EventStream<ChatDelta, AssistantMessage>()
        spawn {
            // 1. 构建 HTTP 请求（SSE）
            // 2. 逐 chunk 发射 ChatDelta
            // 3. 结束时 setResult
        }
        stream
    }
}

// 注册
providerReg.register("my-provider", MyProvider("my-provider"))
```

### 方式二：注册工厂（配置驱动）

适合需要在 `~/.atelier.toml` 里用 `type` 配置的自定义 Provider：

```cangjie
import atelier.provider.*

class DeepSeekFactory <: ProviderFactory {
    public func `type`(): String { "deepseek" }
    public func create(cfg: ProviderConfig): Provider {
        // cfg.name / cfg.baseURL / cfg.apiKey / cfg.headers / cfg.extra 均可用
        DeepSeekProvider(cfg)
    }
}

// 注册工厂
providerReg.registerFactory(DeepSeekFactory())
```

配置：

```toml
[[provider]]
name = "deepseek"
type = "deepseek"          # 匹配工厂 type()
baseURL = "https://api.deepseek.com"
apiKey = "${DEEPSEEK_API_KEY}"
headers = ["x-custom: value"]          # 自定义请求头
extra = { reasoning_effort = "high" }  # 透传扩展参数
```

**内置工厂**（`ProviderRegistry.default()` 自动注册，无需手动）：

| type | 工厂 |
|------|------|
| `openai` | `OpenAIFactory` |
| `anthropic` | `AnthropicFactory` |
| `ollama` | `OllamaFactory` |

### ChatRequest.extra 扩展参数

`ChatRequest.extra: HashMap<String, JsonValue>` 可携带任意扩展参数，透传进请求体：

```cangjie
let extra = HashMap<String, JsonValue>()
extra["reasoning_effort"] = JsonValue.String("high")
extra["top_p"] = JsonValue.Number(0.9)

let req = ChatRequest("model", msgs, 0.7, 100, None, tools, extra)
```

- 三种内置 Provider 会把 extra 里**非保留字段**（model/messages/stream 等除外）原样写入请求体
- 值类型保真：`"high"` 写字符串，`0.9` 写数字
- 自定义 Provider 可完全自行决定如何使用 extra

### 自定义请求头

三种内置 Provider 的构造均支持 `headers: ArrayList<String>`（`"Name: value"` 格式）：

```cangjie
let provider = OpenAIProvider("default", "https://api.openai.com/v1", "sk-xxx",
    ["x-custom: value"])
```

配置层通过 `headers` 字段配置：

```toml
[[provider]]
name = "default"
type = "openai"
baseURL = "https://api.openai.com/v1"
apiKey = "${OPENAI_API_KEY}"
headers = ["x-custom: value", "x-org: my-org"]
```

### ProviderRegistry.default()

`ProviderRegistry.default()` 返回已注册内置工厂的实例（CLI 默认使用）；`ProviderRegistry()` 空构造供完全自控：

```cangjie
let reg = ProviderRegistry.default()   // 带 openai/anthropic/ollama 工厂
let reg = ProviderRegistry()           // 空，完全自控

// 按配置创建 Provider（工厂查 type 创建）
let prov = reg.create(cfg)
```

## 思考模式（DeepSeek）

DeepSeek Reasoner 支持思考模式，通过 `thinkingLevel` 配置：

```toml
[[agent]]
name = "reasoner"
model = "deepseek-reasoner"
thinkingLevel = "high"
```

`thinkingLevel` 可选值：`low` / `medium` / `high`。运行时透传给 OpenAI `reasoning_effort` 参数。

## 重试归谁（重要）

传输级重试**不在 atelier**，而在 `llm_api` 的 `ResilientHttpClient`：

| 错误类型 | 处理 |
|---|---|
| 连接级失败（`SocketException` / `ConnectionException`） | 换新连接重试 **1** 次 |
| 429 / 瞬时 5xx | 退避重试 **3** 次（默认，`statusRetries`） |
| `400` / 解析失败 / auth 失败 | **不重试**，直接抛出（应用级错误重试无意义） |

三个内置 provider（OpenAI / Anthropic / Ollama）的 `chatStreaming()` 都走
`ResilientHttpClient.send`，因此**流式调用也享受上述重试**。

**atelier 侧只处理另一种失败**：超上下文窗口 —— 那时压掉历史头部再重试，
次数受 `CompactionConfig.maxOverflowRetries` 限制。因为只有循环知道怎么压消息。

> ⚠️ **`ProviderMiddleware` 只包 `chat()`（非流式）**，`chatStreaming()` 不经过
> 中间件链。想在流式上做重试/观测，需改 provider 实现而非加 middleware。

> ⚠️ **契约缺口**：`Provider` 接口本身没有声明"重试归实现负责"这条归属，
> 自实现的 Provider 默认**没有**传输级重试。

## 协议能力（默认 conservative）

`llm_api` 支持一组可选工具协议扩展（mid-system、deferred tools、tool references、tool_search、
reasoning replay）。atelier 默认**全部关闭**：请求保持单开头 system、工具 eager、不自动生成
`defer_loading` / `tool_search` / 中途 system / `ToolAdditionBlock` / `ToolReferenceBlock`。

宿主显式开启：

```cangjie
import atelier.agent.*
import atelier.provider.*

let spec = HarnessSpec.default()
    .withProtocolCapabilities(ToolProtocolCapabilities(
        midSystemMessages: true,
        deferredTools: true,
        toolReferences: true))
    .withMidSystemDowngrade(false)
```

生效能力 = **宿主显式开启 ∩ provider.toolCapabilities(model)**，只能收窄、不能扩大；
provider 未声明或返回全关时一律按不支持处理。历史里出现当前策略不允许的协议形状（中途
`SystemMessage`、`ToolAdditionBlock`、`ToolReferenceBlock`、`ToolSearch*`、`deferLoading` 等）时，
运行时在发请求前明确失败，错误信息包含消息下标与类型，不会静默丢弃。

## SDK 扩展原语（默认关闭）

- **延迟工具**：`withToolExposure(policy)` 或 `withDeferredTools(names)` 把工具标为 `Deferred`；
  同时开启 `deferredTools` 且 provider 支持时，请求 tools 中带 `deferLoading = true`。
  工具结果通过 `ToolResult.activatedTools` 声明本次激活的工具，运行时按能力写
  `ToolAdditionBlock`（需要 `midSystemMessages` + `deferredTools`）或 `ToolReferenceBlock`
  （需要 `toolReferences`）；延迟模式下同一 run 的 tools 定义前缀冻结。`load_mcp_toolset`
  已填充激活名单，默认 eager 行为不变。
- **动态尾部上下文**：`withDynamicContext(fn)`，仅当生效的 `midSystemMessages` 开启时在历史尾部
  注入一条 `SystemMessage`，一次 run 最多一次；未开启时不注入、不改初始 system。
- **缓存观测**：`withCacheStats(registry)` 挂载共享 `CacheStatsRegistry`，从每次响应的
  `TokenUsage` 累加 `cacheReadTokens` / `inputTokens` / `cacheWriteTokens` / 请求数，
  可按 session 或总计读取；默认不挂载。
- **图片与 Files API**：atelier 只识别并保留全部图片块形态；压缩、Files API 探测/上传/回退由
  宿主通过 `ProviderMiddleware` 在请求发出前完成，不内置自动压缩或自动上传。
- **toolSearch**：能力位只做门控与透传，不自动生成 `tool_search` 工具或 `ToolSearch*` 消息。

### 宿主图片管线示例（不内置）

压缩与上传属于宿主的模型/端点策略，用 `ProviderMiddleware` 在请求发出前改写消息即可；
atelier 的图片能力中间件用 `isImageBlock` 识别全部形态（含改写后的 `ImageFileBlock` /
`ImageFileDataBlock`），所以改写后的图片仍受视觉能力闸门约束。

```cangjie
class HostImageMiddleware <: ProviderMiddleware {
    public func wrap(inner: Provider): Provider { HostImageWrapper(inner) }
}

class HostImageWrapper <: Provider {
    private let inner: Provider
    public init(inner: Provider) { this.inner = inner }
    public func name(): String { this.inner.name() }
    public func chat(req: ChatRequest): ChatResponse {
        this.inner.chat(rewriteImages(req, this.inner))
    }
    public func chatStreaming(req: ChatRequest): EventStream<ChatDelta, AssistantMessage> {
        this.inner.chatStreaming(rewriteImages(req, this.inner))
    }
}

func rewriteImages(req: ChatRequest, inner: Provider): ChatRequest {
    // 1. 宿主按自己的模型口径压缩图片（可选）；
    // 2. match (inner.filesApiSupport())：Supported 时调用 inner.uploadFile(...)，
    //    把内联 ImageBlock 换成 ImageFileBlock(fileId)；
    // 3. Unsupported / Unknown / 上传失败时保留内联 ImageBlock 或 ImageFileDataBlock。
    // 改写后的请求仍经过协议策略闸门与图片能力中间件。
    req
}
```
