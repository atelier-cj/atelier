package server

import std.collection.*
import atelier.context.{ContextBuilder, PromptSegmentContributor, SegmentStability}
import atelier.session.SessionEnvironment
import atelier.skill.{Skill, SkillRegistry}

func indexOfOrFail(s: String, sub: String): Int64 {
    match (s.indexOf(sub)) {
        case Some(i) => i
        case None => -1
    }
}

@Test
func agUiInstructions_isDynamicAndAfterSkillCatalog() {
    let contributor = AgUiInstructionsContributor("dynamic input")
    @Expect(match (contributor.stability()) {
        case SegmentStability.Dynamic => true
        case _ => false
    }, true)

    let reg = SkillRegistry()
    reg.register(Skill("s1", "desc", None, None, HashMap<String, String>(),
        ArrayList<String>(), "SKILL-BODY", ""))
    let contributors = ArrayList<PromptSegmentContributor>([contributor])
    let builder = ContextBuilder(reg, SessionEnvironment(), contributors: contributors)
    let text = builder.buildSystemText("sys", ArrayList<String>())
    let skillPos = indexOfOrFail(text, "[可用 Skills]")
    let dynamicPos = indexOfOrFail(text, "dynamic input")
    @Expect(skillPos >= 0, true)
    @Expect(dynamicPos > skillPos, true)
}
