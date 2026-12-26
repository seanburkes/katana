# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Now — finish the inner loop (brakes before accelerators)

- [x] Add a local pre-commit hook (or one `just check` target wired into a hook) that
      runs the fast checks before a commit.

## Next milestone — early exceptions

**Learning goal.** Establish ownership of the CPU's exception path before touching
paging. Learn the x86-64 hardware task/descriptor machinery: the kernel GDT (null,
kernel code, kernel data, TSS descriptor), a 64-bit TSS with a dedicated Double Fault
IST stack, 64-bit IDT gate descriptors, and the exact hardware exception frame
(interrupt frame + optional error code, IST stack switch, `iretq`). Define the
assembly-to-Nim boundary for handlers: register save/restore, stack alignment,
error-code normalization (dummy zero for vectors without one), and return/resume
behavior.

**Deliverables.**

- Kernel-owned GDT, TSS (with dedicated IST stack for `#DF`), and IDT installed early
  in `kmain`; external interrupts stay disabled (`cli`, no PIC/APIC).
- IDT handlers for at least `#DE` (0), `#BP` (3), `#UD` (6), `#DF` (8), `#GP` (13),
  and `#PF` (14, reporting `CR2`).
- Assembly entry stubs that normalize every vector to one frame layout and dispatch
  to a Nim handler.
- Fail-closed handlers that print a single deterministic diagnostic line to COM1 and
  halt; `#BP` additionally supports returning via `iretq` to verified register and
  stack state for the resume-path test.
- A reproducible test entry point (e.g. `just test-exceptions`) that boots the kernel
  with a chosen vector triggered deliberately, separate from the normal boot path.

**Reproducible commands.**

- `just build` — unchanged image build.
- `just check` — existing ELF and boot-smoke checks still pass.
- `just test-exceptions` — boots one or more disposable images that trigger the test
  vectors and captures COM1.

**Observable acceptance criterion.**

- Normal boot still emits exactly one `KATANA: BOOT OK\n` and halts with IF clear.
- For each tested vector, serial output after `BOOT OK` contains exactly one line of
  the form `KATANA: EXC <vector> <error-code> <cr2-if-applicable>`; the kernel then
  halts (except the `#BP` return test).
- The `#BP` test prints the exception line, returns via `iretq`, prints a completion
  line exactly once, and halts — proving the frame was restored and the stack is
  still balanced.
- GDB confirms `gdtr`/`idtr` point at the kernel tables, `cs`/`ds`/`ss` use the new
  kernel selectors, `tr` holds the TSS selector, and the `#DF` handler runs on a
  different stack inside the dedicated IST region.

**Verification checks.**

- `just check-elf` still passes (segments, requests, no undefined symbols, no
  FP/SIMD).
- `just check` and `just test-exceptions` pass with the exact line-count assertions.
- GDB inspection of descriptor tables, selectors, and the `#DF` IST stack pointer.
- Source-level test confirming vectors with and without hardware error codes use the
  same normalized frame layout (e.g. `#DE` with error code 0 and `#UD` with dummy 0).

**Out of scope.**

- Enabling external interrupts, PIC/PIE, APIC, timers, or interrupt-driven devices.
- User mode (ring 3), `SYSCALL`/`SYSRET`, TSS I/O permission bitmap, or new ring-3
  selectors.
- Paging changes, page-table management, demand paging, or resolving `#PF`.
- Exception recovery beyond the `#BP` resume test (faults remain fail-closed).
- FP/SIMD state save/restore, SMP, stack guard pages, or kernel stack allocation
  beyond the dedicated static IST stack.

## Later
