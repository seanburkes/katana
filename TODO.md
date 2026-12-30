# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: XSAVE/AVX per-task state

Learning goal: understand why FXSAVE's fixed 512-byte image cannot hold AVX's
upper YMM halves, how CPUID leaves 1 and `0xD` advertise XSAVE/AVX and the
per-component state size, why the OS must set `CR4.OSXSAVE` and program
`XCR0` before executing VEX instructions, how an XSAVE area is laid out
(legacy FXSAVE region, 64-byte header with `XSTATE_BV`, extended YMM region),
and how per-task save/restore, fork snapshots, and exec resets isolate the
wider register file while keeping an FXSAVE fallback for the default `qemu64`
CPU baseline.

Checkpoints:

1. Extend `src/fpu.nim` and `src/boot/fpu.S` with CPUID leaf-1 ECX and leaf-`0xD`
   helpers, `xgetbv`/`xsetbv` wrappers, and `xsave`/`xrstor` helpers with
   memory-only operands (no FP/SIMD register operands in kernel disassembly).
   Detect XSAVE (ECX bit 26) and AVX (ECX bit 28), verify max leaf `0xD`, set
   `CR4.OSXSAVE`, set `XCR0 = 0x7` (x87, SSE, AVX), validate readback and
   leaf-`0xD` subleaf-0 state size (bounded by a fixed maximum), and fail boot
   with a named error if advertised XSAVE/AVX setup is invalid. Keep the
   existing FXSAVE/FXRSTOR path when the CPU does not advertise XSAVE/AVX.
2. Build the default state template for both modes: legacy FCW/MXCSR/MXCSR_MASK
   fields plus an XSAVE header with `XSTATE_BV = 0x7` and zeroed YMM payload;
   expose the active mode (`fxsave` or `xsave`), active state size, and policy
   checks (`CR4.OSXSAVE`, `XCR0` readback, CPUID size bounds).
3. Grow/align per-task state storage in `src/tasks.nim` for the maximum XSAVE
   area (64-byte alignment), update default init/copy loops, and keep eager
   save/restore only on real switches, fork snapshot copying, and exec reset.
4. Extend ring-3 FPU payloads in `src/boot/usermode.S` with conditional AVX
   checks (YMM0/YMM1 patterns across yields and timer preemption, fork
   inheritance/child mutation/parent isolation, and exec poisoning reset via
   `/bin/child`). Update `tools/fixtures/child.S` to check YMM high halves are
   zero on entry only when CPUID advertises XSAVE+OSXSAVE+AVX.
5. Add `src/xsavetest.nim`, `tools/boot/test-xsave.sh`, and `just test-xsave`:
   build with `-d:KatanaXsaveTest=1`, boot with `-cpu qemu64,+xsave,+avx`,
   assert `mode=xsave`, AVX state/fork/exec markers, preemption switches, audit
   counts, clean frames/tasks/TSS/canaries, and no failure diagnostics. Keep
   `just test-fpu` passing on the default `qemu64` FXSAVE fallback and update
   its summary expectations.
6. Update `docs/phase0-contract.md` (CPU baseline/fallback, XSAVE state layout,
   new target/test table row, rejected alternatives) and write
   `docs/tutorial/44-xsave-avx-state.md` from observed serial, CPUID/CR/XCR0,
   and disassembly evidence. Run `just check` and scoped regression suites
   (`test-xsave`, `test-fpu`, `test-user`, `test-fork`, `test-exec`,
   `test-elf`, `test-shell`, `test-fastsyscall`), then commit, merge, push, and
   clean up.
7. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-xsave
just test-fpu && just test-user && just test-fork && just test-exec && just test-elf && just test-shell && just test-fastsyscall
```

Acceptance criterion: `KATANA: XSAVE OK` appears once on COM1 under
`-cpu qemu64,+xsave,+avx` with `mode=xsave`, CPUID/CR/XCR0 policy verified,
YMM/x87/XMM/MXCSR state isolated across yield and timer preemption, fork
inheritance/isolation and exec default reset verified (including `/bin/child`),
no leaked frames/tasks, stack canaries intact, TSS reset, kernel disassembly
free of FP/SIMD register operands, and all scoped regression suites green
including the default-CPU FXSAVE fallback (`just test-fpu`).

Out of scope: AVX2/FMA/AVX-512/AMX state components, XSAVEOPT/XSAVEC/XRSTORS,
XGETBV/XSETBV from ring 3 or user-controlled XCR0 masks, lazy `CR0.TS`/#NM
switching or FPU-owner tracking, signal/ucontext FP frames, ptrace/debug state,
kernel floating point, and changing the default `qemu64` CPU model or
SMP/journaling work.

## Later

### Other later work

- SMP-safe descriptor/task/filesystem locking.
- Journaling or crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters.
