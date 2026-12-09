package atelier.acp

import std.collection.*
import jsonvalue.*
import acp.types.RequestPermissionOutcome
import atelier.interaction.*

// 审批走原生 session/request_permission：选项映射、答复映射、以及"只有审批才走原生"。

func sampleApproval(): UserRequest {
    approvalRequest("ask:1", "bash", JsonValue.String("{\"command\":\"ls\"}"), "要执行 bash 吗？")
}

// optionId 与运行时约定一致；kind 是协议语义（拒绝 → reject_once）
@Test
func approval_optionsMapToProtocolKinds() {
    let opts = approvalPermissionOptions(sampleApproval())
    @Expect(opts.size, 3)
    let ids = ArrayList<String>()
    let kinds = ArrayList<String>()
    for (o in opts) {
        ids.add(o.optionId)
        kinds.add(o.kind)
    }
    @Expect(ids, ArrayList<String>(["allow_once", "allow_always", "deny"]))
    @Expect(kinds, ArrayList<String>(["allow_once", "allow_always", "reject_once"]))
    // 按钮文案取运行时的 label（"允许这一次" 这类），不是 id
    @Expect(opts[0].name, "允许这一次")
}

// 只有 Approval 走原生通道；Choice / Form 没有原生对应物，仍走 elicitation
@Test
func approval_onlyApprovalGoesNative() {
    @Expect(isApprovalKind(sampleApproval()), true)
    let opts = ArrayList<UserOption>()
    opts.add(UserOption("a", "甲"))
    @Expect(isApprovalKind(choiceRequest("ask:2", "选一个", opts)), false)
    @Expect(isApprovalKind(formRequest("ask:3", "填一下", ArrayList<UserField>())), false)
}

// 答复映射：selected 取 optionId；cancelled / 缺 optionId 都按"用户取消"
@Test
func approval_answerMapping() {
    let req = sampleApproval()

    let picked = answerFromPermission(req, RequestPermissionOutcome.selected("allow_always"))
    @Expect(picked.selected, ArrayList<String>(["allow_always"]))
    @Expect(picked.requestId, "ask:1")
    match (picked.status) {
        case UserAnswerStatus.Answered => ()
        case _ => @Fail("selected 必须映射成 Answered")
    }

    let cancelled = answerFromPermission(req, RequestPermissionOutcome.cancelled())
    match (cancelled.status) {
        case UserAnswerStatus.Cancelled => ()
        case _ => @Fail("cancelled 必须映射成 Cancelled")
    }

    // 协议允许 selected 不带 optionId：那不是有效选择，按取消处理（否则会带着空字符串跑下去）
    let noOption = RequestPermissionOutcome()
    noOption.outcome = "selected"
    match (answerFromPermission(req, noOption).status) {
        case UserAnswerStatus.Cancelled => ()
        case _ => @Fail("selected 缺 optionId 必须按取消处理")
    }
}
