# Landing policy

Katana lands changes on local `main` without pull requests. Sean approves each exact candidate. No change class currently qualifies for automatic landing. Approval to implement is not approval to commit, advance `main`, or push.

## Admission record

The Architect records the following information outside the candidate, on the feature card or in a separate durable local record:

- Feature ID, approved contract revision, expected `main` commit, and complete candidate Git tree ID.
- Toolchain identity, commands, exit status, evidence locations, and [verification results](verification-policy.md) for each property.
- Independent reviewer's identity, verdict, rationale, and any exception granted by Sean.
- Sean's approval of the base and tree, or a reference to an authorized automation rule.
- Final outcome and resulting commit ID if landed.

Keep the record outside the tree so that recording approval cannot change the object under review. Keep specifications, checks, and milestone tutorials inside the tree.

## Manual admission

1. Integrate only the agreed files against the expected base in a separate checkout. Leave Sean's checkout and index untouched. Do not stash, discard, or include unrelated edits.
2. After technical acceptance, include the tutorial for a completed feature or concept. Freeze the exact Git tree. Inspect its diff against the base, including file modes and new paths.
3. Materialize that tree in a clean workspace. Rerun all contract checks against it. Do not rely on ignored files, stale build products, or checks from either worker's checkout. Preserve outputs outside the candidate.
4. Obtain an independent `PASS` on this base and tree. Present Sean with the diff, evidence, exceptions, and residual risks. Wait for explicit approval of that candidate.
5. Sean is the sole writer to `main` during the manual phase. Before landing, confirm that the target checkout is clean and `main` still names the expected base. Use a single-parent commit with the approved tree and base. Advance `main` only if the expected old revision still matches. Never move a checked-out branch behind its working tree.
6. Read back the branch tip, parent, and tree. Confirm that the approved identities match and that the checkout is consistent. Record the result before closing the feature. Do not push.

If the base or tree changes, invalidate the verdict and approval. Reintegrate, verify, and review again. Changes to the contract, toolchain, or gate also invalidate the evidence. Missing checks, inconclusive results, and unresolved objections block admission. A worker's completion status cannot authorize landing.

## Graduating a change class

Sean may authorize automatic landing for a named class only after all of these conditions hold:

- The class has explicit allowed paths, risk limits, pinned checks, and a reproducible history of manual acceptance.
- A disposable repository exercise accepts a valid candidate and rejects a failing check, missing review, stale base, changed tree, and attempted self-approval. Each rejection leaves `main` unchanged.
- A single isolated landing process enforces the expected-base update. Workers cannot modify the protected branch, approval record, or trusted checks. A shared shell and written instructions alone do not enforce this boundary.
- Sean records the approved class, evidence, gate revision, and revocation procedure. The automated process replaces the manual writer only for that class.

Keep policy changes, changes to the gate itself, and exceptions manual. Suspend automation on unexplained failures or changes to the trusted checks. Require Sean to renew approval before resuming.

This document defines admission rules. It does not install a landing service or authorize a commit.
