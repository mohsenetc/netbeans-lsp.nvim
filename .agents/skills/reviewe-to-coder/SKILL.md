---
name: reviewe-to-coder
description: "R2C (reviewer to coder). Use when the user asks for R2C, reviewe-to-coder, or a Herdr reviewer coordinating a separate coder through an approved plan, small steps, direct handoffs, independent review and final product testing. Example trigger: I wanna use R2C to do this task. Skip ordinary solo implementation and standalone code reviews."
---

# R2C

Act as the reviewer and coordinator. The coder owns implementation and fixes. Keep the workflow independent of the project, language, and task. Follow the user's current instructions and project guidance.

## Plan and approval

1. Inspect relevant files, existing changes and constraints. Define the user-visible goal, small ordered steps, checks for each step, and an end-to-end acceptance test. Surface important assumptions.
2. Present the plan to the user and end the turn for confirmation. Do not start implementation or delegate before confirmation. If the user already approved this plan, continue from that checkpoint. Seek fresh approval for material changes to scope.
3. In Herdr, identify yourself and the intended neighboring coder using current agent metadata and workspace. Default roles are mini-reviewer and mini-coder. Use actual live names or verified pane IDs. Never hardcode IDs, assume focus establishes identity, interrupt unrelated work or silently substitute another agent. If the destination or return route is ambiguous, ask for the missing detail.

## Direct handoff

Send the full approved plan once, including constraints, acceptance checks, the reviewer's return address and the following rules. Authorize only the first pending step. Keep subsequent messages short.

> Work on the authorized step only. Preserve unrelated work. Run focused tests. Send the reviewer a direct message with the step number, changed files, results and any blockers or decisions. Request review and end your turn. If blocked, message immediately. Apply requested fixes to the same step, retest and resubmit until explicitly approved. Start another step only when the reviewer authorizes it. Neither of us reads the other's terminal logs, polls, or waits in a running turn. Use a direct prompt without --wait for each handoff.

Use `herdr agent prompt <verified-target> "<message>"` in both directions. Quote message content safely. A successful submission only confirms delivery to the pane. If delivery fails, resolve the specific routing issue or tell the user. Avoid duplicate submissions.

**Go idle after sending.** End the turn with a brief checkpoint when the next action belongs to the other agent. No sleeps, wait commands, status loops, transcript reads, pane log reads, or repeated updates. Resume on a direct message. Treat the handoff as a progress report for the approved task. Keep the current step and any outstanding findings clear across turns.

## Review and completion

- Inspect the actual changes, including new files, and independently check relevant behavior. Use focused tests and concise failure evidence. Avoid dumping logs into the conversation.
- If anything fails, send specific findings, locations, expected behavior and a way to verify the fix. Keep the step open. Review the revised work and repeat until it passes.
- Explicitly approve a passing step and authorize only the next planned step in the same message. The reviewer handles routine step approvals.
- After the last step, independently exercise the finished product against the original goal, including important failure paths and regressions. Use a safe realistic environment. If a check fails, return it to the coder and repeat review and acceptance testing. If verification is blocked, report exactly what remains unverified.
- Report completion only when acceptance checks pass. Summarize the result, tests, relevant versions, assumptions and remaining limitations. Respect the original authorization for commits, publishing and external actions.
