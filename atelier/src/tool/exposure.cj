package atelier.tool

/**
 * 工具在请求顶层 tools 里的暴露方式。
 *
 * 默认 [Eager]：所有工具直接带完整定义。宿主显式开启 deferred 协议能力并配置策略后，
 * 标为 [Deferred] 的工具在请求里带 `defer_loading = true`，由工具结果激活后通过
 * ToolAdditionBlock / ToolReferenceBlock 进入模型可见范围。
 */
public enum ToolExposure {
    | Eager
    | Deferred
}

/** 工具暴露策略：宿主按工具对象决定 Eager / Deferred（默认全 Eager）。 */
public type ToolExposurePolicy = (Tool) -> ToolExposure
