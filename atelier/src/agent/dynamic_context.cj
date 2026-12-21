package atelier.agent

import atelier.message.Message
import atelier.session.SessionEnvironment
import std.collection.*

/**
 * 动态尾部上下文提供者：返回本次 run 要追加到历史尾部的文本。
 *
 * 只有在生效的 midSystemMessages 能力开启时运行时才会把它写成 SystemMessage；
 * 否则不注入、不改初始 system 前缀（宿主可自行用 beforeTurn 钩子处理）。
 * 参数：(sessionId, sessionEnv, 当前历史快照)。一次 run 最多调用/注入一次。
 */
public type DynamicContextFn = (String, SessionEnvironment, ArrayList<Message>) -> String
