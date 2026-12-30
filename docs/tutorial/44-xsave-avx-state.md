# 44. XSAVE and AVX Per-Task State

The FXSAVE milestone gave every task a 512-byte snapshot of x87 and SSE state.
That was enough for `xmm0..xmm15`, the x87 stack, and `MXCSR`, but AVX makes
each XMM register twice as wide: `ymm0..ymm15` have 256 bits, and the upper 128
bits are not stored anywhere in the 512-byte FXSAVE image. Suppose task A loads
a 256-bit pattern into `ymm0`, a timer interrupt switches to task B, and task B
loads a different 256-bit pattern. When A resumes, what does it read from the
upper half of `ymm0`?

If the kernel still uses `fxsave`/`fxrstor`, the upper halves are never saved
and restored; A sees B's bits or whatever happened to remain in the hardware.
The CPU has a wider mechanism for exactly this: **XSAVE/XRSTOR**, a
componentized state image whose size and layout are described by CPUID leaf
`0xD`, enabled by `CR4.OSXSAVE` and `XCR0`. This milestone detects XSAVE and
AVX, configures them when available, uses a 64-byte-aligned XSAVE area for each
task, and keeps the old FXSAVE path as a fallback for the default `qemu64` CPU
model, which does not advertise either feature.

## The state image stops being a fixed 512 bytes

In the FXSAVE world the layout was one fixed page of 512 bytes. XSAVE keeps
that legacy region at the start for compatibility, then appends a 64-byte
header and an extended region for components enabled in `XCR0`:

```text
offset    size   field
0x000     512    legacy FXSAVE-compatible region
                 FCW, FSW, FTW, MXCSR, MXCSR_MASK, ST0..ST7/MM0..MM7,
                 XMM0..XMM15 low 128 bits
0x200     8      XSTATE_BV   bitmask of components present in this image
0x208     8      XCOMP_BV    compaction bitmap (0 for standard XSAVE)
0x210     48     reserved
0x240     256    YMM_Hi128[0..15]: upper 128 bits of YMM0..YMM15
```

With `XCR0 = 0x7` (x87 bit 0, SSE bit 1, AVX bit 2), the required size is
`512 + 64 + 256 = 832` bytes. Katana does not hardcode 832: it queries CPUID
leaf `0xD`, subleaf 0, EBX after enabling the features and stores that active
size. The per-task storage is a bounded 4096-byte slot with 64-byte alignment,
large enough for the observed 832-byte AVX image and with headroom for future
bounded components, while still rejecting an unexpectedly large CPUID size
with `fpuBadXsave`.

The kernel never executes `vzeroupper` or touches a YMM register itself; it is
still compiled with `-mgeneral-regs-only`. The assembly helpers in
`src/boot/fpu.S` only name a memory operand:

```text
  katana_fpu_save_xsave(area)     mov $7,%eax; xor %edx,%edx; xsave (%rdi)
  katana_fpu_restore_xsave(area)  mov $7,%eax; xor %edx,%edx; xrstor (%rdi)
```

The EDX:EAX pair is the requested-feature bitmap. Mask `0x7` matches the
enabled `XCR0` bits, so the instruction saves and restores x87, SSE, and AVX
without asking for a component the OS did not enable.

## Detecting and enabling XSAVE/AVX

`fpuInit()` (`src/fpu.nim:83`) keeps the baseline checks first: CPUID leaf 1
EDX must advertise FXSR, SSE, and SSE2. Then it reads CPUID leaf 1 ECX:

```text
  ECX bit 26  XSAVE
  ECX bit 28  AVX
  CR4 bit 18  OSXSAVE
  XCR0 bits   bit 0 x87, bit 1 SSE, bit 2 AVX
```

If both XSAVE and AVX are advertised, `fpuInit()`:

1. Checks that CPUID max leaf (`leaf 0` EAX) is at least `0xD`.
2. Sets `CR4.OSFXSR`, `CR4.OSXMMEXCPT`, and `CR4.OSXSAVE` (`src/fpu.nim:100`).
3. Clears `CR0.EM`/`CR0.TS` and sets `CR0.MP` as before.
4. Executes `xsetbv` with `ECX = 0` and `EDX:EAX = 0x7`, then reads `XCR0`
   back with `xgetbv` and requires an exact match (`src/fpu.nim:106`).
5. Reads leaf `0xD` subleaf 0: EAX must contain all requested bits, and EBX is
   the required area size. The size must be between 576 and `FpuStateSize`
   (`4096`) or boot fails with `fpuBadXsave`.

If the CPU does not advertise both XSAVE and AVX, Katana deliberately stays in
`fmFxsave` mode and uses the old 512-byte instructions. That is the path taken
under the default pinned `qemu64` model; `just test-xsave` boots QEMU with
`-cpu max` to exercise the wider path. `fpuPolicyOk()` (`src/fpu.nim:133`)
checks both the live control registers and, in XSAVE mode, `CR4.OSXSAVE`,
`XCR0`, and the CPUID state size so a test cannot pass on a stale mode flag.

The default template (`buildDefaultState`, `src/fpu.nim:68`) zeroes the full
bounded buffer and writes the legacy default fields (`FCW=0x037F`,
`MXCSR=0x1F80`, `MXCSR_MASK=0xFFFF`). In XSAVE mode it also sets the first
byte of `XSTATE_BV` at offset `0x200` to `0x07`, telling `XRSTOR` that all
three components are present and valid; the YMM region is zero. A fresh task
therefore observes `ymm0 == 0`, `ymm1 == 0`, `MXCSR == 0x1F80`, and a clean x87
status word.

## One aligned buffer per task, one eager switch path

`src/tasks.nim` grows the per-task state array to
`array[MaxTasks, array[FpuStateSize, uint8]]` with 64-byte alignment
(`src/tasks.nim:104`), because `XSAVE`/`XRSTOR` require 64-byte alignment while
FXSAVE only needed 16. The helpers around it do not change shape:

```text
  fpuStatePtr(id)            64-byte-aligned pointer into fpuStates[id]
  initTaskFpuState(id)       copy the full default template
  copyTaskFpuState(dst,src)  copy the full state image on fork
  taskResetCurrentFpuState() reset the slot and restore live state on exec
```

The scheduler still saves/restores only on a real task change
(`src/tasks.nim:1365`, `1379`): same-task timer returns skip both instructions.
`taskForkCurrent` still calls `fpuSave` on the parent before copying the image
(`src/tasks.nim:717`), and `SYS_EXEC` still resets the current task to the
default template. Those call sites now dispatch through `fpuSave`/`fpuRestore`
(`src/fpu.nim:161`, `169`), which choose `xsave`/`xrstor` or
`fxsave`/`fxrstor` from `modeValue`.

The full 4096-byte slot is zeroed and copied; only the active 832 bytes are
touched by `xsave`/`xrstor`. That keeps the copy loops simple and deterministic
without making the instruction image any larger than the CPUID-reported size.

## Proving YMM isolation from ring 3

The new `src/xsavetest.nim` and `src/boot/usermode.S` payloads mirror the FPU
milestone but use 256-bit patterns. A small `CHECK_YMM` macro in the payload
spills a YMM register to the stack with `vmovdqu` and compares all four 64-bit
lanes against the expected data page, so it checks the upper 128 bits as well
as the lower 128. The state-isolation payload tests two tasks:

- Task A installs two distinct nonzero 256-bit patterns in `ymm0` and `ymm1`
  with `MXCSR = 0x1F80`.
- Task B installs different patterns with `MXCSR = 0x3F80`.
- Both first verify the fresh-task default image has zero `ymm0`/`ymm1` and
  `MXCSR = 0x1F80`.
- Each yields once, verifies its patterns, then spins for 20 ms while timer
  preemption switches between them, checking both YMM registers and MXCSR on
  every iteration.

The fork payload loads parent patterns into `ymm0`/`ymm1`, forks, has the child
verify inheritance, mutate both YMM registers to different patterns, and exit;
the parent waits and checks its own YMM registers are still the original
patterns. The exec payload poisons `ymm0`/`ymm1` (and MXCSR/x87) and calls
`SYS_EXEC /bin/child ["child","avx"]`. `tools/fixtures/child.S` now reads CPUID
leaf 1 ECX and, when XSAVE+OSXSAVE+AVX are present, checks that `ymm0` and
`ymm1` are zero before exiting 42. On the default `qemu64` CPU the CPUID gate is
false, so the existing FXSAVE tests and `/bin/child` users keep the same
behavior.

Observed XSAVE run:

```sh
$ just test-xsave
  ok    XSAVE/AVX policy, YMM isolation, fork inheritance, exec reset (build/serial-xsave.bin)
xsave: all variants passed
```

Serial capture:

```text
KATANA: BOOT OK
XSAVE: state ok
XSAVE: fork ok
ELF: child argv=child,avx
XSAVE: exec ok
XSAVE: summary mode=xsave stateBytes=832 preemptSwitches=16
KATANA: XSAVE OK
```

The default-CPU fallback still passes the original suite:

```sh
$ just test-fpu
  ok    model + ring-3 FPU isolation, fork inheritance, exec reset (build/serial-fpu.bin)
fpu: all variants passed
```

with:

```text
FPU: summary mode=fxsave preemptSwitches=17
KATANA: FPU OK
```

Binary evidence from the default build confirms the assembly helpers are
present and the kernel still has no FP/SIMD register operands in its
disassembly:

```text
ffffffff80001271 T katana_read_xcr0
ffffffff8000127e T katana_write_xcr0
ffffffff8000128e T katana_fpu_save_xsave
ffffffff80001299 T katana_fpu_restore_xsave
ffffffff800012a4 T katana_fpu_save
ffffffff800012a8 T katana_fpu_restore
```

```text
ffffffff8000128e <katana_fpu_save_xsave>:
ffffffff8000128e:  b8 07 00 00 00  mov    $0x7,%eax
ffffffff80001293:  31 d2           xor    %edx,%edx
ffffffff80001295:  0f ae 27        xsave  (%rdi)
```

`just check-elf` reports `no FP/SIMD register operands in disassembly`; the
`vmovdqu`/`vinsertf128` instructions live only in the `.rodata.userprog`
ring-3 payload section, not in kernel code. The aligned state arrays are
visible in the symbol table:

```text
ffffffff801cf600 b fpuDefaultState__fpu_u81
ffffffff804b74c0 b fpuStates__tasks_u92
```

## Scoped regression run

```sh
just check
just test-xsave && just test-fpu && just test-user && just test-fork &&
just test-exec && just test-elf && just test-shell && just test-fastsyscall
```

All passed. `just check` passed the ELF contract and one `KATANA: BOOT OK` on
the default FXSAVE fallback. `just test-fpu` confirmed the default CPU path is
unchanged; `just test-xsave` confirmed the XSAVE/AVX path; `test-user`,
`test-fork`, `test-exec`, `test-elf`, `test-shell`, and `test-fastsyscall`
covered the scheduler/context/loader/fixture interactions.

## What was verified and what was not

Verified under QEMU/OVMF and the kernel model tests:

- CPUID leaf-1 XSAVE+AVX detection, leaf-`0xD` supported bits and 832-byte
  state size, `CR4.OSXSAVE`, `XCR0 = 0x7` readback, and policy validation;
- 64-byte-aligned bounded task state storage, default template with
  `XSTATE_BV=0x7` and zero YMM data, and `xsave`/`xrstor` selected only when
  XSAVE/AVX are available;
- YMM0/YMM1 256-bit pattern isolation across cooperative yield and timer
  preemption, including distinct MXCSR values;
- fork snapshot inheritance/child mutation/parent isolation and exec reset
  through `/bin/child` conditional YMM checks;
- FXSAVE fallback on default `qemu64` (`just test-fpu` still `mode=fxsave`);
- audit counters, no leaked frames/tasks, stack canaries, TSS reset, and
  `check-elf` disassembly constraints; all scoped regression suites green.

Not implemented or verified:

- no AVX2/FMA/AVX-512/AMX or other XCR0 components beyond x87/SSE/AVX, no
  XSAVEOPT/XSAVEC/XRSTORS, and no dynamic resizing beyond the fixed 4096-byte
  slot cap;
- no user-mode `XGETBV`/`XSETBV` policy or per-task XCR0 masks;
- no lazy `CR0.TS`/`#NM` switching or FPU-owner tracking; eager save/restore on
  real switches remains the policy;
- no signal-frame/ucontext FP state, ptrace/debug-register state, kernel
  floating point, or changes to the default `qemu64` CPU model;
- no SMP, journaling, or other later work.

## Summary

1. `src/fpu.nim` and `src/boot/fpu.S` detect XSAVE/AVX, set `CR4.OSXSAVE` and
   `XCR0 = 0x7`, query and validate the 832-byte state size, and choose
   `xsave`/`xrstor` with an FXSAVE fallback for the default `qemu64` baseline.
2. `src/tasks.nim` gives every task a 64-byte-aligned 4096-byte state slot with
   an XSAVE-aware default template, eager save/restore on real switches, fork
   snapshot copy, and exec reset.
3. Ring-3 AVX payloads and `src/xsavetest.nim` prove YMM/x87/SSE/MXCSR
   isolation, fork inheritance, and exec reset, while `just test-fpu` keeps the
   FXSAVE fallback green.

## Things to try

- Run `just test-fpu` and `just test-xsave` and compare `mode=` in the two
  summaries. Which CPUID bit decides which path `fpuInit()` takes?
- Change `Xcr0X87SseAvx` from `0x7` to `0x3` (x87+SSE only) while leaving the
  XSAVE path enabled. What happens to the AVX payload, and why does `XSTATE_BV`
  no longer cover the YMM region?
- Remove `fpuSave` from `scheduleFromTrap()` and run `just test-xsave`. Which
  payload fails first: the fresh-task default check, the yield check, or the
  timer-preemption spin?
- Change `child.S`'s AVX check to inspect only `xmm0` (the low 128 bits). Which
  exec-reset failure would that miss?
- Why does `FpuStateSize` need to be 64-byte aligned for XSAVE while FXSAVE
  only required 16-byte alignment? What would happen if a task buffer were
  only 16-byte aligned and `xsave` were executed on it?
