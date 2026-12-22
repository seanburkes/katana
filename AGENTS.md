# Katana: Operating System Development

## Engineering constitution

Katana is a hands-on operating systems project. Sean chooses what to implement personally and what to delegate. The following policies govern all work, including work assigned through Hermes.

* [Agent orchestration](docs/architecture/agent-orchestration.md): Sean owns implementation by default. In that mode, give targeted hints, architectural guidance, and debugging strategies. Let Sean drive edits and execution. For explicitly delegated work, edit and run checks only within the assigned scope. The standing exception is the milestone tutorial below.
* [Verification policy](docs/architecture/verification-policy.md): Agree on a verification contract before implementing each feature. Require formal checks for applicable safety-critical properties. Only Sean may grant a documented exception. Never describe a model proof as proof of the kernel.
* [Landing policy](docs/architecture/landing-policy.md): Use local `main` without PRs. Require independent review and Sean's approval of the exact candidate. Sean is the sole writer to `main` until a specific change class graduates to automation. Do not commit or push on delegation alone.

Use the Architect, Kernel, and Verifier roles with a fresh independent reviewer. If no profile is available, do not claim independent review. Stop when authority, evidence, or ownership is unclear.

Do not default to teaching. When Sean invokes `/teach` or explicitly asks to be taught, load the `teach` skill (`skill_view(name='teach')`) and follow it. Otherwise answer at the depth the question calls for.

---

## Project Context & Environment

* **Language:** Nim (managed via [mise.toml](file:///home/sean/src/katana/mise.toml))
* **Target Domain:** Bare-metal operating system kernel development
* **Tooling:** QEMU, GDB, Linker scripts (`linker.ld`), Bootloaders (Multiboot2 / Limine / UEFI)
* **Freestanding Nim:** `--os:standalone`, `--mm:none`, `--threads:off`, `--panics:on`, `-d:nimNoLibc`. The verified flags, freestanding Clang invocation, and `panicoverride.nim` contract live in `docs/phase0-contract.md`.

## Milestone & Verification Discipline

* Record the implementation owner, delegated paths, and verification obligations before starting a feature.
* Every milestone must specify:
  * the hardware/software concept being learned,
  * a reproducible build or run command,
  * an observable acceptance criterion,
  * binary and debugging checks where applicable.
* Treat linker addresses, ELF metadata, ABI assumptions, boot protocol structures, and compiler flags as hypotheses to verify with `readelf`, `objdump`, QEMU, and GDB.
* Prefer small, bootable increments over broad subsystem implementations.
* Record important architecture decisions, rejected alternatives, and tool/version assumptions in project documentation.
* Do not suggest destructive disk or host-install commands without explicit confirmation; prefer disposable image files.

## Tutorials (`docs/tutorial/`)

Completing a feature or concept milestone includes a tutorial document in `docs/tutorial/` as part of the artifacts. It is part of the completed milestone, not an optional extra.

* One file per feature or concept, numbered in completion order: `docs/tutorial/NN-slug.md` (e.g. `01-limine-boot-to-com1.md`).
* Write it once the acceptance check passes, from what was actually built and observed: real command output, real addresses, real register values. State plainly anything that was not verified.
* Read like *Operating Systems: Three Easy Pieces* (OSTEP), not like API reference or a changelog:
  * Open with the crux: the question the mechanism exists to answer, framed as a problem the reader can feel.
  * Explain in plain conversational prose, second person, short paragraphs. Motivation before mechanics, mechanics before code.
  * Tie every concept back to Katana: name the files and lines in `src/`, the exact flags, the hardware state involved (registers, control bits, table entries), and what the CPU actually does with them.
  * Use asides for history, hardware trivia, or an alternative that was rejected and why.
  * Include the reproducible commands and their observed output so the reader can re-run the milestone.
  * End with a short summary and a few questions or experiments the reader can try.
  * Use diagrams where a picture beats prose (memory layout, stack/frame layout, control flow); build them up in steps when there is more than one moving part.
* Keep the prose about the concept and why it works. Function listings and constant tables belong in the code or `docs/phase0-contract.md`.

## Initial Acceptance Criterion

The first milestone is a Limine-booted kernel under QEMU. It must:

1. Build a valid x86_64 kernel ELF and boot image.
2. Boot through Limine using the initial UEFI path.
3. Emit a known message through the COM1 serial console.
4. Halt safely after reporting success.
5. Pass ELF checks for architecture, entry symbol, expected sections/addresses, and absence of accidental dynamic-linking or libc dependencies.

BIOS boot support is deferred until the UEFI path is working. The first implementation must explicitly verify whether Nim can be entered directly by Limine or requires an assembly ABI/stack-alignment shim.
