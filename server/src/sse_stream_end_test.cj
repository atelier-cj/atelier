package server

import std.collection.*
import atelier.message.*
import atelier.agent.*

// SSE 流的结束判据：只有 run 收尾事件（AgentEndEvent）算结束。
//
// 曾经「回合 stopReason == Error」也提前收尾 —— 那会吞掉紧随其后的 AgentEndEvent，
// 客户端收不到 RUN_FINISHED，停在一个没有终态的流上。失败本身已由回合事件表达。

@Test
public func sseStream_endsOnlyOnAgentEnd() {
    let failed = AssistantMessage(ContentList.ofText("[provider error] boom"), "m", "fake",
        StopReason.Error, TokenUsage(0, 0), 0)
    @Expect(sseStreamDone(TurnEndEvent(failed, ArrayList<ToolResultMessage>(), TurnEndReason.Failed)), false)
    @Expect(sseStreamDone(AgentEndEvent(ArrayList<Message>(), TurnEndReason.Failed)), true)
    @Expect(sseStreamDone(MessageEndEvent(failed)), false)
}
