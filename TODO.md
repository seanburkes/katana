# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone: fast system-call path (`SYSCALL`/`SYSRET`)

Learning goal: replace the `int 0x80` privilege-transition path for user
syscalls with the x86-64 `SYSCALL`/`SYSRET` mechanism while preserving the
existing syscall numbers and legacy `int 0x80` compatibility. Understand the
MSR contract (`IA32_EFER.SCE`, `IA32_STAR`, `IA32_LSTAR`, `IA32_FMASK`), why
`SYSCALL` does not switch stacks or push a frame, how to build the same
normalized `ExceptionFrame` on the task kernel stack, and how to return through
`sysretq` with user `rip`/`rflags`/`rsp` while keeping blocking retries,
fork/COW, exec, signals, and timer preemption intact.

Checkpoints:

1. Add CPUID extended-feature and MSR read/write helpers; implement
   `src/fastsyscall.nim` with selector/MSR constants, `fastSyscallInit()`
   (enable `EFER.SCE`, program `STAR` kernel/user bases, `LSTAR` entry,
   `FMASK` for TF/IF/DF/IOPL/NT/AC), and `fastSyscallPolicyOk()` readback
   validation. Wire it into boot and fail closed with a named diagnostic if
   `SYSCALL`/`SYSRET` is missing.
2. Add `src/boot/fastsyscall.S` entry/return support: save user `rsp` in a
   one-CPU scratch slot, switch to the current task kernel stack (updated on
   every task switch alongside TSS `rsp0`), build the 176-byte normalized
   `ExceptionFrame` with user `rip`/`rflags`/`rsp`/`ss`, dispatch through the
   existing `katanaExceptionDispatch`, and route trap return to `iretq` (old
   `int 0x80`/fault) or `sysretq` (tagged fast-syscall frame). Preserve legacy
   `int 0x80` path.
3. Keep the syscall surface unchanged and make blocking rewinds work for both
   two-byte instructions (`int $0x80`, `syscall`). Migrate user C fixtures
   (`init.c` and the C probes) to the `syscall` instruction; leave assembly
   fixtures on `int 0x80` to retain legacy coverage. Add ring-3 fast-path
   payloads and a `src/fastsyscalltest.nim` self-test covering policy/MSR
   readback, unknown syscall/error return, GPR and RFLAGS preservation
   (`RCX`/`R11` clobber only), write/yield/exit, blocking `SYS_WAIT` retry,
   fork child return, `SYS_EXEC` transition, timer preemption, and legacy
   `int 0x80` non-regression with audit counters for fast entries and
   `sysretq` returns.
4. Add `tools/boot/test-fastsyscall.sh` and `just test-fastsyscall`, update
   `docs/phase0-contract.md`, verify with `just check && just test-fastsyscall`
   plus scoped `just test-user`, `just test-fork`, `just test-exec`,
   `just test-fs`, `just test-fpu` (and `just test-all` before landing), and
   write `docs/tutorial/38-fast-syscall-path.md` from observed evidence.
5. Reset this section to `## Next milestone — not yet specified` when done.

Reproducible commands:

```sh
just check
just test-fastsyscall
just test-user && just test-fork && just test-exec && just test-fs && just test-fpu
```

Acceptance criterion: `KATANA: FASTSYSCALL OK` appears once on COM1 in the
positive self-test, with fast entry and `sysret` audit counts advancing,
blocking/fork/exec/preemption phases passing, legacy `int 0x80` still working,
no leaked frames/tasks, and `just check` / scoped suites green. ELF checks
must still reject FP/SIMD operands and confirm no undefined symbols. GDB /
binary checks verify `IA32_*` MSR values and that the entry symbol matches
`LSTAR`.

Out of scope: `syscall` arguments beyond the existing three-register ABI,
`sysret` fault/security hardening beyond user-canonical frames, XSAVE/AVX
state, fast-path microbenchmarking/performance claims, 32-bit compatibility
mode, SMP per-CPU MSR/scratch handling, seccomp/audit filters, and migrating
built-in assembly payloads or shell semantics.

## Later

### Other later work

- XSAVE/AVX state, and SMP-safe descriptor/task/filesystem locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
