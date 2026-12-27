# 04 — Hardware interrupts & time

## The question

So far Katana can respond to CPU faults and page faults, but everything it
does is **synchronous**: the CPU executes an instruction, maybe traps, and
continues only because our code asked it to. An operating system also needs
events that arrive *while it is doing something else*. A key press, a network
packet, or simply the passage of ten milliseconds has to interrupt the current
instruction stream, save enough state to resume it, and run a handler that
was not in the call stack.

The x86-64 machine gives us a path for that: the Interrupt Descriptor Table
we already built, plus an interrupt controller that can assert an external
interrupt line. But we do not own that controller yet. The legacy 8259 PIC
might be waiting to deliver an IRQ to an IDT gate that does not exist. The
Local APIC is sitting at a physical MMIO address we have not mapped. And even
if we enable it, we have no clock: the Local APIC timer counts in its own
units, and nothing in its registers tells us how many of those units are one
second.

This milestone answers two questions in order:

1. **How does firmware tell us where the interrupt controller is, and how do
   we turn async delivery on without letting an unhandled interrupt triple
   fault us?** We ask Limine for the ACPI RSDP, walk the ACPI tables to the
   MADT, mask the old PIC, map and enable the BSP Local APIC, and install IDT
   gates for external vectors.
2. **What is one tick worth in real time?** We calibrate the Local APIC timer
   against a polled PIT channel whose 1.193182 MHz input clock is documented,
   program it to fire periodically, and let a minimal handler maintain a
   monotonic tick counter.

Normal boot still prints `KATANA: BOOT OK` once, but it no longer stops with
interrupts disabled. After setup it enters an `sti; hlt` idle loop; timer
interrupts keep arriving silently while the CPU waits between them.

## Asking ACPI where the interrupt controller is

We could assume the Local APIC is at `0xFEE00000` and there is one CPU, but
that is a guess about the machine. On x86-64, firmware describes interrupt
controllers in ACPI tables. Limine can hand us the Root System Description
Pointer (RSDP), so the first step is a new request in
`src/boot/limine.nim:108`. The `.limine_requests` section now contains, in
order: the start marker, base revision tag, HHDM, memory-map, executable-
address, RSDP request, and end marker. That makes the section `0x108` bytes
instead of `0xd8`, and `just check-elf` checks the exact 33 qwords and the
new size:

```text
$ just check-elf
  ok    .limine_requests size 0x108
  ...
  ok    start marker, base revision tag (6),
        HHDM/memmap/executable-address/RSDP requests, end marker in order
```

Under base revision 6 the RSDP response's `address` field is already an HHDM
**virtual** address, not a physical one. That does not mean we trust it. In
`src/acpi.nim:205`, `parseAcpiRoot()` treats every firmware pointer and table
as untrusted bytes:

* It first checks that the RSDP 20-byte range is HHDM-mapped through the
  validated Limine memory map (`isHhdmPointerMapped()` in `src/memory.nim`).
  `HHDM_OFFSET + P` is only valid for ranges the memory map says are covered,
  and a firmware bug could hand us a pointer outside that coverage.
* It validates the `"RSD PTR "` signature and the 20-byte v1 checksum. For
  ACPI 2.0+ (revision >= 2) it also reads the 32-bit length, validates the
  extended checksum over that length, and prefers the 64-bit `XSDT` over the
  32-bit `RSDT`.
* For the root table it validates the signature, length, entry-size
  divisibility, HHDM coverage, and checksum before walking entries. Every
  table entry is a **physical** address, which must be converted through the
  HHDM after checking that its header range is mapped.
* Every table pointed to by the root gets its SDT header length, mapped
  range, and checksum checked. A table whose entry extends past the root
  table's declared length, or whose checksum fails, is rejected. There must
  be exactly one table with signature `"APIC"` (the MADT).

Any failure returns an `AcpiError`, and `bootFailAcpi()` at
`src/acpi.nim:527` prints a deterministic reason such as

```text
KATANA: BOOT FAIL: ACPI table checksum is invalid
```

and halts before `BOOT OK`.

Once the unique MADT is found, `parseMadt()` (`src/acpi.nim:129`) walks its
variable-length entries with the same paranoia: every entry needs at least
its two-byte header, its length must fit inside the table, and known entry
types have exact expected sizes. It records the Local APIC base from the
MADT header (and applies a type-5 Local APIC Address Override if present),
counts I/O APIC, interrupt-source-override, and NMI entries for diagnostics,
and requires exactly one enabled Processor Local APIC entry. Enabled x2APIC
entries (type 9) are rejected because this milestone uses xAPIC MMIO, not
x2APIC MSR delivery. A missing or malformed Local APIC base, entry overrun,
or duplicate override fails closed.

On the observed QEMU q35 / OVMF boot with one CPU, reading the retained
`madtInfoValue` through GDB gave:

```text
(lapicPhys = 0xfee00000, cpuCount = 0x1, bspApicId = 0x0,
 ioApicCount = 0x1, overrideCount = 0x5, flags = 0x1,
 lapicOverridden = 0x0)
```

So this machine has one enabled CPU with Local APIC ID 0, the Local APIC at
`0xFEE00000`, one I/O APIC left for a later milestone, and five interrupt
source overrides we did not need to program yet. `flags = 1` is the PCAT
compatibility bit. The kernel copies these facts into its own `MadtInfo`
instead of continuing to depend on mutable ACPI memory.

### Testing the ACPI parser without bad firmware

How do you test that malformed ACPI tables are rejected when QEMU's real
tables are perfectly valid? `acpiSelfTest()` (`src/acpi.nim:384`) allocates
one zeroed 4 KiB frame, gets its HHDM virtual address, and builds synthetic
RSDP/XSDT/MADT/FACP tables in it with valid checksums. Then it mutates one
thing at a time and calls `parseAcpiRoot()` again, checking that each case
returns the exact expected error:

* bad RSDP signature, v1 checksum, v2 checksum, and length;
* missing root table, bad root signature, bad root length, bad checksum;
* bad MADT table checksum, duplicate MADT, missing MADT, unmapped table;
* truncated MADT entry, entry length < 2, bad Local APIC base;
* no enabled CPU, multiple enabled CPUs, enabled x2APIC;
* a valid Local APIC address override that must change the resulting base;
* unmapped and null RSDP pointers.

The test then frees the frame. This is much cheaper and more deterministic
than trying to persuade OVMF to boot with a corrupted ACPI table.

## Silencing the PIC and mapping the Local APIC

Even on an APIC machine, the legacy 8259 PIC still exists in QEMU's q35
chipset. If an IRQ line is unmasked, it can assert a maskable interrupt that
has nothing to do with our Local APIC setup. `picMaskAll()` in
`src/apic.nim:112` therefore writes `0xFF` to both PIC data ports
(`0x21` master and `0xA1` slave) and reads them back. The interrupt self-test
asserts both read `0xFF`. We never remap or use the PIC; it stays masked for
the whole milestone.

The Local APIC is an MMIO device. Its page at `0xFEE00000` is **not** in the
HHDM (the memory map classifies it as reserved, not an HHDM-mapped type), so
we cannot just add `HHDM_OFFSET`. In `apicInit()` (`src/apic.nim:120`) we map
one page at `0xFFFFF00000000000` using the existing `mapMmioRange()` path.
That gives a supervisor-only, non-executable, uncacheable (`PCD`) mapping and
rejects usable RAM as an MMIO target. The self-test later checks the PTE
permissions and that the page maps the MADT-provided physical frame.

Before touching MMIO registers we configure `IA32_APIC_BASE` (MSR `0x1B`)
through the assembly MSR helpers in `src/boot/apic.S:27`. We require xAPIC
mode: bit 10 (`x2APIC`) must be clear; we write the MADT base address and the
global enable bit 11, preserving the read-only BSP bit, and verify the
readback. Then the register block is accessed through volatile assembly
helpers `katana_mmio_read32()` / `katana_mmio_write32()`
(`src/boot/apic.S:9`), not through ordinary Nim loads that the compiler could
reorder or coalesce.

The initialization sequence in `apicInit()` is all done with `IF=0`:

1. Register the spurious-vector handler in the IDT dispatch table.
2. Read the APIC version and ID registers. The self-test/observed values on
   this QEMU machine were version `0x50014` and ID `0`; the ID must agree
   with both the MADT's enabled CPU entry and CPUID leaf 1's initial APIC ID
   (`katana_cpuid_apic_id()` in `src/boot/apic.S:51`).
3. Set the task priority register `TPR` to 0 so no priority class is masked,
   and mask every local LVT entry (`timer`, `thermal`, `perf`, `LINT0`,
   `LINT1`, `error`).
4. Clear the error status register `ESR` and verify it reads zero.
5. Write the Spurious Interrupt Vector Register `SVR` with vector `0xFF` and
   the APIC software-enable bit 8, then check the low nine bits read back as
   `0x1FF`. From this point the Local APIC is enabled, but `IF` is still 0
   and all LVT inputs are masked.

The spurious handler in `src/apic.nim` deliberately does not write EOI. A
spurious interrupt is never marked in-service in the APIC's ISR, so EOI is
both unnecessary and potentially wrong. Real interrupts — the self-IPI and
timer — do write EOI after their work.

## External vectors and a self-IPI

The IDT already had gates for vectors 0–31. Now `exceptionsInit()`
(`src/exceptions.nim:125`) installs interrupt gates for all 256 vectors,
using stubs in `src/boot/isr.S:185` and a 256-entry stub table at
`src/boot/isr.S:464`. Vectors 0–31 still go through the CPU exception path;
vectors 32–255 go through a small registry in `src/exceptions.nim`:

```nim
TimerVector* = 0x20'u8
SelfIpiVector* = 0x21'u8
SpuriousVector* = 0xFF'u8
```

Each external stub is an `ISR_NOERR` stub: it pushes a dummy error code and
its vector number, then jumps to the same common assembly path as CPU
exceptions. The common path saves all 15 general-purpose registers, aligns
the stack for the Nim call, calls `katanaExceptionDispatch()`
(`src/exceptions.nim:194`), restores every register, and returns with
`iretq`. Because the IDT gate is an **interrupt gate** (`type_attr=0x8e`),
the CPU automatically clears `IF` on entry; the handler runs with maskable
interrupts disabled and `iretq` restores the caller's `RFLAGS`.

`registerIrqHandler()` (`src/exceptions.nim:181`) refuses exception vectors
and out-of-range vectors. If an external vector arrives with no registered
handler, dispatch prints

```text
KATANA: IRQ 48 UNHANDLED
```

and halts. That fail-closed path is tested by `just test-interrupts` variant
2: it sends a self-IPI on vector `0x30` (48) and expects exactly that line
once, with no `INTR OK` completion.

To test real asynchronous delivery, the interrupt self-test registers a
handler on vector `0x21`, sends a fixed IPI to itself via the Interrupt
Command Register (`ICR` high/low at `0x310`/`0x300`), and then executes the
assembly routine `katana_test_ipi_regs()` (`src/boot/apic.S:132`). That
routine loads known values into all caller-saved GPRs, executes `sti; hlt;
cli`, and checks every register after `iretq`:

```asm
    movl $0x11223344, %eax
    ...
    sti
    hlt
    cli
    cmpq $0x11223344, %rax
```

The IPI is sent with destination shorthand "self" (ICR low bit 18) and a
vector; `apicSendSelfIpi()` polls ICR delivery-status bit 12 with a bounded
loop so a broken controller fails instead of hanging forever. The handler
verifies the frame's vector, increments a count, and writes EOI (`0xB0`).
The self-test asserts the handler ran exactly once, the count is one, EOI
cleared the in-service registers (`apicInServicePending()` reads the eight
ISR words at `0x100`–`0x170` and requires all zero), and all registers
survived. The `sti`/`hlt` sequence also proves the CPU actually wakes from
`hlt` when the interrupt arrives, rather than returning immediately.

The assembly helpers behind this live in `src/boot/apic.S`: `katana_cli`,
`katana_sti`, `katana_irq_save`/`katana_irq_restore` (save and restore
`RFLAGS` with `pushfq`/`popfq`, not blindly re-enabling interrupts),
`katana_wait_irq` (`sti; hlt; cli`), and `katana_idle_forever`
(`sti; hlt; jmp`) at lines 66–125.

## Time: calibrating a timer against a documented clock

The Local APIC timer is a down-counter clocked from the APIC bus; the
hardware does not tell us its frequency in a portable way. What it does tell
us is a register we can start and read. We need an independent reference
clock whose frequency we know. The PIT (Programmable Interval Timer) on
every PC-compatible machine has a documented input of **1.193182 MHz**. We
use channel 2, which does not assert an IRQ for us; we poll its output bit.

`calibrateLapicTimer()` (`src/timer.nim:81`) does the calibration:

1. Mask the channel-2 gate via port `0x61` bit 0, program channel 2 in mode
   0 (terminal count) with binary, lobyte/hibyte access and count `11932`
   (`0xB0` to command port `0x43`, count bytes to port `0x42`). That count is
   about `11932 / 1.193182 MHz ≈ 10 ms`.
2. Program the Local APIC timer for one-shot mode with LVT masked, divide-by-1
   (`0xB` to the timer divide register), and initial count `0xFFFFFFFF`.
3. Raise the PIT gate to start the reference interval and poll port `0x61`
   bit 5 until the PIT output goes high, with a bounded spin limit. A timeout
   returns `tePitTimeout`.
4. Read the Local APIC current count and stop the timer. `elapsed =
   0xFFFFFFFF - remaining`. If it is zero, fail as `teNoTimerCounts`;
   otherwise `hz = elapsed * 1_193_182 / 11932`. Reject values outside
   100 kHz–2 GHz as `teImplausibleRate`.

On the observed QEMU q35 run, GDB read the retained globals:

```text
lapicHzValue   = 0x3bd7d015  = 1,003,999,253 Hz
timerReloadValue = 0x9932b8  = 10,039,992 counts per 100 Hz tick
```

The calibrated value varies slightly between boots because both sides of the
measurement are polled in QEMU's emulated time; the self-test accepts the
documented broad range rather than hardcoding a QEMU frequency. For a 100 Hz
tick, the reload count is `hz / 100 = 10,039,992`. It fits in 32 bits and is
loaded into the timer's initial-count register.

`timerInit()` (`src/timer.nim:102`) registers the timer handler on vector
`0x20`, masks the LVT timer while calibrating, then sets LVT to
`TimerVector | LvtTimerPeriodic` (unmasked periodic mode) and loads the
reload count. The handler at `src/timer.nim:57` is deliberately tiny:

```nim
proc timerIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  discard frame
  tickCountValue = tickCountValue + 1'u64
  apicEoi()
```

No serial output, no allocation, no variable work. `tickCountValue` is a
volatile 64-bit global; `ClockSnapshot` (`src/timer.nim:147`) reads it with
`irqSave()`/`irqRestore()` so a caller gets a consistent `{ticks,
nanoseconds}` pair, and `ticksToNs()` uses a division guard before
multiplying by the period to avoid 64-bit overflow. This is monotonic
elapsed time, not wall-clock or calendar time.

### Ordering, `IF`, and the idle loop

The order in `src/kernel.nim` is another safety rule:

1. COM1, base revision, GDT/TSS/IDT, physical memory, paging.
2. ACPI/MADT discovery (`acpiInit()`), then Local APIC bring-up
   (`apicInit()`).
3. Unless this is the interrupt-only test variant, calibrate and start the
   periodic timer (`timerInit()`).
4. Only now print `KATANA: BOOT OK`.
5. Run any compile-selected self-test variant, or enter
   `idleForever()` (`src/boot/apic.S:118`):

```asm
katana_idle_forever:
    sti
.Lidle_forever:
    hlt
    jmp .Lidle_forever
```

All descriptor gates, handlers, controller state, and timer setup are ready
before `IF` becomes 1. The `sti` instruction defers interrupt recognition
until after the following instruction, so the pair `sti; hlt` is the standard
race-free way to wait for the next interrupt; the handler returns through
`iretq` and the CPU goes back to the `jmp`/`hlt` loop. Fatal paths still use
`cli; hlt` in `katana_halt`, and normal boot emits no timer output.

## Observing the state under GDB

Attaching GDB to a normally booted kernel after a few seconds showed the CPU
parked in `katana_idle_forever` (`0xffffffff80001c11`, the `jmp` after
`hlt`), with the timer running:

```text
$eflags = 0x286        IF=1 (bit 9), plus reserved/always bits
$cr0    = 0x80010011   PG (31), WP (16), PE
$cr3    = 0x0000000000001000  kernel PML4 frame
madtInfoValue:
  lapicPhys = 0xfee00000, cpuCount = 1, bspApicId = 0,
  ioApicCount = 1, overrideCount = 5, flags = 1,
  lapicOverridden = 0
lapicVersion = 0x50014, lapicId = 0
lapicHzValue = 0x3bd7d015 (1,003,999,253 Hz)
timerReloadValue = 0x9932b8 (10,039,992)
timerReady = 1
tickCountValue = 0x13f (319) on one attach, 0x1ac (428) on another
```

`IF=1` is set only after `BOOT OK`; the timer handler is silent, and the tick
counter advances at roughly 100 Hz while the CPU is in `hlt`. The GDB context
also showed the self-IPI test's target state: the LAPIC's MMIO mapping is at
`0xFFFFF00000000000`, supervisor/writable/NX/PCD, and EOI leaves the ISR
words zero.

## Reproducible checks and test cases

The new targets are wired into `justfile`:

```text
$ just test-interrupts
  ok    variant 1: 'KATANA: INTR OK' once, halted (build/serial-intr-1.bin)
  ok    variant 2: 'KATANA: IRQ 48 UNHANDLED' once, halted (build/serial-intr-2.bin)
interrupts: all variants passed

$ just test-time
time: KATANA: TIME OK (once) from build/serial-time.bin
```

`test-interrupts` builds `-d:KatanaIntrTest=1` and `2`. Variant 1 runs the
synthetic ACPI/MADT parser tests, checks the PIC IMR is `0xFF`, checks the
LAPIC MMIO PTE and SVR/TPR/ESR, verifies the external IDT gates exist, sends
a self-IPI, checks the register-preservation assembly routine, and asserts
the handler count and post-EOI ISR state, then prints `KATANA: INTR OK`
once. Variant 2 sends vector `0x30` with no handler and checks the
fail-closed `KATANA: IRQ 48 UNHANDLED` line once. Both scripts assert
`BOOT OK` appears exactly once, no `PANIC`/`BOOT FAIL`/failure line appears,
and QEMU remains alive in a halt loop.

`test-time` builds `-d:KatanaTimeTest=1`. Besides checking the calibrated
rate and periodic LVT fields, it:

1. waits for a tick with `sti; hlt; cli` and requires the tick counter to
   increase;
2. measures four polled 50 ms PIT intervals with interrupts enabled and
   counts timer ticks (expected `20 ± 4` ticks, a 200 ms window with 20%
   tolerance);
3. checks the resulting tick delta against the PIT reference, checks
   `nanoseconds == ticks * 10_000_000`, and requires the EOI'd ISR state to
   be clear.

Then it prints `KATANA: TIME OK` once. The serial-count check also requires
exactly two `KATANA:` lines (`BOOT OK` and `TIME OK`), which catches any
accidental serial output from the timer ISR.

Existing milestones still pass after the IDT expansion: `just test-exceptions`
now explicitly clears the vector-`0x80` gate before using `int $0x80` to
provoke `#GP`, because vector 128 now has a legitimate external gate.
`just test-memory`, `just test-paging`, and `just check` also pass.

## What this milestone verified and what it did not

Verified under QEMU q35 / OVMF with the pinned toolchain:

- Limine RSDP request bytes and section size (`0x108`) are checked by
  `just check-elf`.
- Real RSDP/XSDT/MADT discovery works; malformed synthetic ACPI tables fail
  with deterministic errors.
- The legacy PIC is masked, the Local APIC page is mapped with uncacheable
  supervisor/NX permissions, and the xAPIC is enabled and verified against
  MADT/CPUID IDs.
- External IDT gates share the exception frame path, preserve GPRs across
  `iretq`, write EOI on real interrupts, skip EOI on spurious interrupts, and
  fail closed on unhandled vectors.
- The Local APIC timer is calibrated against polled PIT channel 2, runs in
  periodic mode at 100 Hz, and maintains a monotonic tick/uptime counter that
  agrees with an independent PIT reference within tolerance.
- Normal boot enters an interrupt-enabled `hlt` idle loop after `BOOT OK`
  and emits no further serial output.

Not verified or deliberately out of scope for this milestone: SMP/AP startup,
cross-CPU IPIs, x2APIC, I/O APIC programming, device/MSI/MSI-X routing, PIC
remapping, HPET/RTC/TSC/TSC-deadline clock sources, PIT IRQ delivery,
wall-clock time, timer wheels/schedulers/preemption, ACPI AML/DSDT parsing,
power management, user mode, and FP/SIMD state save/restore.

## Summary

1. `src/boot/limine.nim` requests the RSDP; `src/acpi.nim` validates the
   HHDM-mapped RSDP, XSDT/RSDT, and every table header before parsing the
   MADT and requiring one enabled xAPIC BSP.
2. `src/apic.nim` masks both 8259 PICs, maps the Local APIC through
   `mapMmioRange()`, enables xAPIC via `IA32_APIC_BASE`, configures TPR/LVT/
   SVR, and provides EOI and self-IPI helpers.
3. `src/exceptions.nim` and `src/boot/isr.S` install external-vector gates
   32–255, route them through a handler table with a fail-closed unhandled
   path, and preserve the normalized register frame across `iretq`.
4. `src/timer.nim` calibrates the Local APIC timer against PIT channel 2,
   programs a periodic 100 Hz timer, and exposes interrupt-safe monotonic
   ticks and nanoseconds; `src/boot/apic.S` provides the `cli`/`sti`/
   `irq_save`/`wait_irq`/`idle_forever` primitives.
5. `just test-interrupts`, `just test-time`, and the existing checks verify
   the whole path, including GDB inspection of the idle loop, MADT fields,
   calibrated rate, and advancing tick counter.

## Things to try

- Change `TimerTickHz` from `100` to `1000` and run `just test-time`.
  The expected PIT-reference tick count changes from 20 to 200; does QEMU's
  emulated timer still stay within a reasonable tolerance, and what happens
  to interrupt overhead?
- Move `apicSendSelfIpi(SelfIpiVector)` to *after* `sti; hlt` in a variant.
  Why can the second `hlt` with `IF=1` wake on an IPI that was already
  pending, and what happens if the IPI arrives just before `hlt`?
- Make the MADT parser accept the generic unknown-entry path for type 7
  (Local SAPIC) and test a synthetic table containing one. What length fields
  and string bytes would you need to validate, and why is skipping unknown
  types risky?
- Lower `MaxLapicHz` below the calibrated frequency and watch where boot
  fails: does it fail before or after `KATANA: BOOT OK`, and is `IF` still
  clear when `bootFailTimer()` halts?
