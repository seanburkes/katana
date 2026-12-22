# Agent orchestration

Sean chooses who implements each feature. If the assignment is unclear, Sean owns implementation. Keep one feature in integration at a time. Parallelize implementation and verification only after both owners accept the same contract.

## Authority

| Role | Owns | Must not do |
| --- | --- | --- |
| Sean | Direction, learning goals, delegation, exceptions, and landing approval | Treat a design decision as verification evidence |
| Architect (`katana-architect`) | Scope, design decisions, assignments, integration, tutorial, and admission request | Change an approved obligation to clear a failure |
| Kernel (`katana-kernel`) | Delegated implementation, tests, build, and hardware evidence | Approve its own change or edit the verifier's checks |
| Verifier (`katana-verifier`) | Independent properties, models, proofs, conformance checks, and counterexamples | Repair product code to make a check pass |
| Reviewer (fresh session) | Independent verdict on the integrated candidate | Author the change or its verification artifacts |

These are role assignments, not claims that the profiles are provisioned. When Sean implements, Kernel advises unless Sean delegates a specific part. Assign verification files separately. Do not infer write permission from membership in a group or access to a checkout.

## Coordination

Use the `Katana Engineering` group for decisions and questions. Address the Architect by default. Use the local `katana` Hermes Kanban board for assignments, dependencies, evidence links, and verdicts. Use `local-only` completion contracts. A completed worker card does not authorize landing.

Until the board exists, keep the same record in a project-local feature brief approved by Sean. If neither exists, stop before dispatch. Copy decisions that change the design into the repository. Do not depend on chat history, another profile's memory, or a Raspberry Pi workspace.

## Feature record

Before implementation, the Architect records the following information:

- Feature ID, base commit, learning goal, owner of each writable path, and Sean's delegation.
- Intended behavior, excluded behavior, interfaces, hardware assumptions, and unresolved decisions.
- A [verification contract](verification-policy.md) with a reproducer and a failure condition for each obligation.
- Dependencies, evidence locations, stop conditions, and the person who resolves each open question.

The Architect approves the design. The Verifier confirms the obligations independently. Record both decisions. Escalate disagreements to Sean before starting work.

## Handoffs

1. Start implementation and verification tasks from the recorded base. Give each writer an isolated checkout. For uncommitted work, ask Sean which changes to include. Never assume a new worktree contains them.
2. Kernel or Sean returns the implementation and execution evidence. The Verifier returns the checks and their assumptions. Each handoff records the base, changed paths, reproducible patch or revision, commands, results, and gaps. Preserve the artifacts before releasing the workspace.
3. The Architect combines both outputs in a clean candidate. The Verifier checks the mapping against the integrated code. Run the technical checks before writing the tutorial.
4. After technical acceptance, the Architect writes the milestone tutorial required by [AGENTS.md](../../AGENTS.md). Freeze the complete candidate and follow the [landing policy](landing-policy.md).
5. Give a fresh reviewer the contract, diff, candidate identity, and evidence without the authors' deliberations. Ask which defect could survive all checks. Record the verdict and its rationale before admission.

## Failure routing

| Verdict | Next owner and action |
| --- | --- |
| `PASS` | Architect requests admission. |
| `IMPLEMENTATION_DEFECT` | Implementation owner fixes the reproducer. |
| `SPECIFICATION_DEFECT` | Architect reopens the contract with the Verifier. |
| `MODEL_DEFECT` | Verifier repairs the model and repeats the negative control. |
| `INSUFFICIENT_EVIDENCE` | Owner of the missing check supplies reproducible evidence. |
| `DECISION_REQUIRED` | Sean resolves the tradeoff or declines the change. |

For any non-pass, block admission and attach the smallest reproducer or missing decision. If a retry produces the same failure without new evidence, stop and escalate. Never reassign review to an author because an independent reviewer is unavailable.
