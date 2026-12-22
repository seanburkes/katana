# Verification policy

Every feature needs an approved verification contract before implementation. Formal verification is mandatory for applicable safety-critical properties. The Verifier must justify the method for each property. A passing model cannot substitute for running the kernel.

## Contract

Record one row per property. Name the harm first. State what must hold, the assumptions, the evidence required, the exact command, and what result rejects the change. Include the covered files and operations, tool versions, bounds, and exclusions. Mark an unknown as open, never as passed.

Treat memory ownership, address validity, privilege boundaries, interrupt ordering, and synchronization as safety-critical. If a safety property lacks a feasible formal check, escalate to Sean. Cost or missing tools do not make a property inapplicable. The Architect and Verifier must agree on any non-applicability rationale before work starts.

## Evidence classes

Use all relevant classes. They answer different questions and do not replace one another.

| Class | Claim | Required evidence |
| --- | --- | --- |
| V0 Observed | The stated run produced the expected behavior. | Inputs, environment, command, and observed trace. |
| V1 Tested | The implementation passes repeatable checks. | Positive, negative, and regression results for the actual implementation. |
| V2 Model checked | No violation occurred in the explored model. | Model, configuration, bounds, assumptions, checked properties, and completed run. |
| V3 Proven | A theorem holds under stated assumptions. | Checked theorem, pinned dependencies, and reviewed axiom set. |
| V4 Implementation verified | The implementation satisfies the specification within a stated scope. | Machine-checked correspondence identifying the exact implementation layer, semantics, and trusted components. |

Require V1 for executable changes and V0 for hardware behavior. Choose V2, V3, or V4 to match the safety claim. Documentation-only changes need consistency and link checks, not invented kernel evidence.

## Selecting a method

- For frame ownership and alignment, prefer Lean 4 proofs over a mathematical model. Check the required theorem names and statements. Inspect transitive dependencies with `#print axioms`. Reject incomplete proofs, `sorryAx`, and axioms outside the contract's approved set.
- For interleavings, use TLA+ and TLC. Record process counts, finite domains, fairness assumptions, and any state constraints. Match each atomic action to the actual synchronization boundary. A bounded run cannot establish unrestricted liveness.
- For selected generated C operations, evaluate CBMC with explicit unwind bounds and unwinding assertions. For solver checks with Z3, record the formula and expected result. A timeout, an incomplete exploration, or `unknown` is not a pass. Identify excluded assembly, device behavior, and compiler assumptions.

## Connecting the model to Katana

Map each modeled operation to the source symbol and relevant generated code or instruction. Compare the implementation with the model on shared inputs. Include errors, boundary values, and invalid transitions. A successful comparison supports conformance but does not establish V4.

For each formal property, introduce a deliberate defect in a disposable copy. Show that the check detects the intended failure. Also challenge the implementation check with a broken implementation when the model is separate. A syntax error does not count. Restore the original input and rerun. Keep the counterexample and the passing result.

For example, a frame allocator must never issue the same live frame twice. Prove that the model preserves exclusive ownership. Separately, remove the implementation's allocation mark in a disposable copy. The conformance test must detect the duplicate allocation even if the Lean proof still passes.

## Boot milestone

For the [Phase 1 contract](../../PLAN.md), inspect the ELF entry, load segments, request bytes, and dependencies. Capture the first instruction and stack state under GDB. Use that evidence to decide whether direct Nim entry needs a shim. Observe the expected COM1 message and halted path under QEMU with UEFI. A serial message alone does not establish safe entry or halt. Record any safety obligations separately before implementation.

## Exceptions and drift

Only Sean can grant a written, candidate-specific exception. Record the property, reason, residual risk, compensating evidence, owner, and expiry or recheck condition. Mark the property as waived, never proven. An exception requires manual landing approval and cannot suppress a known defect.

If covered code, assumptions, tools, or requirements change, reopen the mapping and rerun the relevant negative controls. Bind the final evidence to the [candidate record](landing-policy.md).
