# Katana: Operating System Development

Do not default to teaching. When Sean invokes `/teach` or explicitly asks to be taught, load the `teach` skill (`skill_view(name='teach')`) and follow it. Otherwise answer at the depth the question calls for.

See [WORKFLOW.md](WORKFLOW.md) for the feature-worktree flow and local check commands.

---

## Project Context & Environment

* **Language:** Nim (managed via [mise.toml](file:///home/sean/src/katana/mise.toml))
* **Target Domain:** Bare-metal operating system kernel development
* **Tooling:** QEMU, GDB, Linker scripts (`linker.ld`), Bootloaders (Multiboot2 / Limine / UEFI)
* **Freestanding Nim:** `--os:standalone`, `--mm:none`, `--threads:off`, `--panics:on`, `-d:nimNoLibc`. The verified flags, freestanding Clang invocation, and `panicoverride.nim` contract live in `docs/phase0-contract.md`.

## Freestanding Nim gotchas

* Do not return or assemble `string` values at runtime: under `--mm:none` and
  `-d:nimNoLibc`, Nim emits a dependency on `system.copyString` and fails to
  build. Use enum error codes and print string literals with
  `serial.writeString`; string parameters for literals are fine.
* Nim identifiers cannot start with `_` or use keywords such as `end`. Bind
  assembly symbols with `{.importc: "__kernel_start".}` instead of naming a
  variable `__kernel_start`.
* Nim global symbols get module/counter suffixes (for example
  `timerIrqCountValue__timer_u58`). Look them up with
  `nm build/kernel.elf | grep <name>` before using them in GDB, or mark
  verification-visible globals with `{.exportc.}`.

## Milestone & Verification Discipline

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
