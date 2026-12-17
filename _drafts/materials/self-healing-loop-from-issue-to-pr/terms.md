# English terms for the draft

- **feedback** is the original support message. **Triage** classifies it and checks whether the reported defect is observable.
- An **expectation** is a machine-checkable condition on extraction output. An **incident** records a failed expectation, the input and the base revision.
- The **repair loop** handles an incident. One **attempt** runs the **repair agent** on a fresh checkout to produce a **patch**.
- A **regression test** runs on the base revision (RED) and with the patch (GREEN). The **verifier** independently checks the patch, including a recheck of the captured page.
- **Review** is the maintainer's decision on a specific patch. **Approve** allows publication of a **draft PR**. Merge and deployment stay manual.
- The **repair skill** is the project-specific instruction file. A **retro** examines past attempts and reviews to propose changes.
- A **Repair Eval** measures agent performance. An **eval case** is a saved task. An **eval run** evaluates a configuration on a set of cases. A **trial** is one attempt on one case.
