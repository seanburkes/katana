# 05 — Interrupt safety, tickless deadlines, and telemetry

## The question

Katana can now take a timer interrupt and return to an `hlt` loop, but three
assumptions are still doing quiet work. First, `irqSave()`/`irqRestore()` only
save and restore raw `RFLAGS`; there is nothing that tracks nesting, nothing
that refuses a second inner unlock from turning interrupts back on while an
outer caller still needs them off, and nothing that notices a handler writing
EOI outside an acknowledged interrupt. Second, time is a 100 Hz periodic tick:
the CPU wakes up a hundred times a second even when it has no work, and if
interrupts stay masked past a tick, a counter incremented by one silently loses
the elapsed time. Third, we claim the ISR is tiny and bounded, but we have no
measurement of how long it actually takes or how many times it ran.

This milestone answers three questions in order:

1. **What is the contract around masked interrupts?** A guard that nests
   correctly, restores the *outer* saved IF state, and records misuse; a
   written ISR contract; and checks that EOI and handler registration cannot be
   done in the wrong context.
2. **How does time stay honest without a periodic tick?** Calibrate a
   free-running TSC against the PIT, queue absolute deadlines in a fixed array,
   program the Local APIC timer in one-shot mode for the next deadline, and
   sleep in `sti; hlt` until then. Keep late IRQs and overdue callbacks
   observable instead of silently pretending the tick was on time.
3. **How expensive is an interrupt?** Timestamp ISR entry and exit with the
   TSC, keep per-vector counters and a fixed ring of recent samples, and run a
   bounded IPI burst that must remain observable and not wedge the kernel.

Normal boot still prints exactly one `KATANA: BOOT OK\n`, but the idle loop is
now tickless: with no queued deadlines the timer is stopped and the CPU halts
until an external interrupt arrives.

## Part A — The interrupt guard and its audit trail

### Why raw save/restore is not enough

The old helpers in `src/boot/apic.S` did:

```asm
katana_irq_save:
    pushfq
    cli
    popq %rax
    ret
```

That is fine for one caller, but consider nested code:

```nim
var outer = irqLock()
var inner = irqLock()
irqUnlock(inner)
# outer must still be holding interrupts off here
irqUnlock(outer)
```

If `irqUnlock` simply executed `sti`, the inner unlock would re-enable
interrupts while `outer` still expects them masked. The fix is the classic
`push_off`/`pop_off` discipline used by xv6: only the outermost lock records
the incoming IF state, and only the outermost unlock restores it. In
`src/exceptions.nim:116`, `irqLock()` saves `RFLAGS` through
`katana_irq_save()`, increments `irqDepthValue`, and returns an `IrqGuard`
carrying the depth at which it was taken:

```nim
let flags = katanaIrqSave()
if irqDepthValue == 0'u32:
  irqSavedFlagsValue = flags
irqDepthValue = irqDepthValue + 1'u32
```

`irqUnlock()` (`src/exceptions.nim:128`) checks that the guard is active and
matches the current depth, decrements, and only when depth returns to zero
restores `irqSavedFlagsValue`. An inner unlock leaves IF alone (disabled)
because the outer guard still owns it. The assembly save helper now does
`pushfq; cli; popq` (`src/boot/apic.S:90`) so the flags are captured and the CPU
masked before any Nim bookkeeping runs. We also added a read-only
`katana_read_rflags` for assertions and `katana_rdtsc` for timekeeping.

The guard replaces every old raw `irqSave()`/`irqRestore()` pair in
`src/timer.nim`, `src/apic.nim`, and the tests. Clock reads, deadline queue
changes, and timer re-arming all use `var guard = irqLock()` / `irqUnlock(guard)`.

### Misuse becomes a counter, not a silent bug

The audit struct in `src/exceptions.nim:54` counts what went wrong:

- `unbalancedUnlocks` — unlock twice, unlock a copied guard, or unlock at the
  wrong depth. The bad unlock does not corrupt the depth or enable IF.
- `waitWhileMasked` — `waitForInterrupt()` called while a guard is held. It
  returns immediately and records the violation instead of executing
  `sti; hlt` while holding the lock.
- `waitInIrq` — `waitForInterrupt()` called from inside an interrupt handler
  (context depth is tracked separately from guard depth).
- `eoiViolations` — `apicEoi()` called outside an acknowledged real interrupt,
  or from the spurious vector. `apicEoi()` now returns `bool`
  (`src/apic.nim:98`) and consults `irqValidateEoi()` (`src/exceptions.nim:168`)
  before touching the EOI register.
- `duplicateRegistrations` and `exceptionRegistrations` — `registerIrqHandler()`
  (`src/exceptions.nim:288`) refuses vector `< 32`, nil handlers, and any
  vector that already has a handler.

The dispatch path (`src/exceptions.nim:307`) also records `nestedIrqEntries`
and `irqWhileLockedEntries` if an external interrupt somehow arrives while
another handler or a masked section is active, then exposes
`irqInInterruptContext()`, `irqOffDepth()`, and `irqCurrentVector()` so
handlers can see the context they are running in.

The written ISR contract lives at the top of `src/exceptions.nim`:

- handlers run with IF clear and must not enable interrupts or call
  `waitForInterrupt()`;
- work is bounded: no serial output, no allocation, no unbounded loops;
- EOI is written only for an acknowledged real vector through `apicEoi()`;
- timer callbacks run inside the timer ISR before that EOI, so they follow the
  same rules.

`src/irqsafety.nim` boots `-d:KatanaIrqSafetyTest=1` and exercises all of this
from `runIrqSafetySelfTest()` (`src/irqsafety.nim:36`): nested lock depth and
IF state, deliberate double unlock, wait-while-masked, EOI outside a handler,
exception-vector and duplicate registration, handler-visible context, and a
32-IPI sequential burst. It prints one `KATANA: IRQSAFE OK` line and halts.

## Part B — One-shot deadlines and a monotonic TSC timebase

### Why the periodic tick had to go

The old 100 Hz periodic APIC timer was easy to reason about, but it woke the
CPU 100 times every second even when the only deadline was minutes away. Worse,
`tickCountValue` was a software counter: if interrupts were masked for 250 ms,
the counter simply advanced when interrupts came back (or lost time altogether
depending on how it was programmed). A one-shot timer can program the exact
next deadline, and a free-running counter can tell us how much real time passed
even while the timer was not running.

### Calibrating two clocks from PIT channel 2

`calibrateClocks()` (`src/timer.nim:118`) reuses the existing 10 ms polled PIT
channel-2 interval (`11932` counts at `1,193,182 Hz`). While the PIT runs, it
also captures `rdtsc` before and after the wait and reads the LAPIC current
count. Both rates are computed with the same ratio and range-checked:

- LAPIC timer: 100 kHz–2 GHz (`MinLapicHz`/`MaxLapicHz`);
- TSC: 1 MHz–10 GHz (`MinTscHz`/`MaxTscHz`), with a sanity cap before the
  multiply so a nonsense TSC cannot overflow into a plausible-looking value.

On the observed QEMU q35 boots, GDB read:

```text
normal boot: lapicHzValue = 0x3bd86cb9 (1,004,039,353 Hz)
             tscHzValue   = 0xdc510066 (3,696,296,038 Hz)
time test:   lapicHzValue = 0x3bb7d519 (1,001,903,385 Hz)
             tscHzValue   = 0xdbebc656 (3,689,662,038 Hz)
irqsafety:   tscHzValue   = 0xdc4c425b (3,695,985,243 Hz)
```

The exact values drift a little between boots because both sides are polled in
emulated time; the tests check documented broad ranges rather than hardcoding
one host's numbers. `tscTicksToNs()` (`src/timer.nim:150`) converts whole
seconds and the remainder separately so the intermediate product stays inside
64 bits; the same split conversion turns a nanosecond delay into an APIC
initial count in `apicCountForDelay()` (`src/timer.nim:172`), capped at
`0xFFFFFFFF`.

`timerInit()` (`src/timer.nim:256`) registers the timer handler, calibrates,
takes a TSC base, stops the timer, and leaves the LVT timer unmasked in
one-shot mode with the timer vector:

```nim
apicTimerSetLvt(uint32(TimerVector))   # bit 17 clear = one-shot
apicTimerStop()
```

There is no `ApicLvtTimerPeriodic` bit anywhere in the new initialization path.

### The deadline queue is a pure module

`src/timerqueue.nim` contains no hardware or time calls. It is a fixed array of
16 entries with insert, cancel, update, next-deadline, and pop-expired
operations. Each entry has a monotonic token, a deadline in monotonic
nanoseconds, a callback pointer, a context pointer, and an insertion `order`.
Selection compares `(deadlineNs, order)`, so equal deadlines run in insertion
order and an update moves the entry behind entries already at that deadline.
Token allocation skips zero and wraps without colliding with live entries.
There is no allocation and no unbounded loop anywhere in the queue.

`runTimerQueueUnitTests()` in `src/timer.nim` exercises the module before
touching hardware: nil callback rejection, full capacity, cancel and update
semantics, invalid tokens, same-deadline ordering, update ordering, near-max
`uint64` deadlines, and token wraparound through `0xFFFFFFFF` to `1`.

### Programming the next deadline and sleeping tickless

`armNextLocked()` (`src/timer.nim:195`) looks at the earliest deadline. If the
queue is empty, it writes `0` to the APIC timer initial count so the hardware
stops counting and leaves `timerArmed = false`. Otherwise it computes the
remaining nanoseconds from `tscNsNow()`, converts to a count, programs the
one-shot timer, and remembers `timerArmedTargetNs` for late accounting.

`timerScheduleAfter()`/`timerScheduleAt()` (`src/timer.nim:303`) take the IRQ
guard, insert the deadline, and re-arm the hardware while interrupts are off.
`timerCancel()` and `timerReschedule()` do the same after queue changes. If a
callback schedules another timer while the timer ISR is already draining, the
`timerDrainActive` flag suppresses redundant hardware writes; the handler
re-arms once at the end.

`timerIdleWaitOnce()` (`src/timer.nim:356`) is the tickless idle step:

```nim
var guard = irqLock()
let now = tscNsNow()
if timerQueueNextDeadline(deadlineQueue, nextDeadline) and nextDeadline <= now:
  programOneShotCount(1'u32)   # already due: do not sleep past it
else:
  armNextLocked(now)           # or stop the timer when queue is empty
irqUnlock(guard)
waitForInterrupt()             # sti; hlt; cli
```

`timerIdleLoop()` loops that step. If a deadline is already due, the timer is
armed with the minimum count, so `sti; hlt` wakes immediately through the
normal interrupt path rather than sleeping until a stale far-future deadline.
With no deadlines, the timer is stopped and the CPU stays in `hlt` until an
external interrupt arrives. `src/kernel.nim:87` calls `timerIdleLoop()`
instead of the old `idleForever()`.

### Callbacks, overruns, and bounded ISR work

`timerIrq()` (`src/timer.nim:214`) does a bounded amount of work. It reads the
TSC, counts the interrupt, and compares the entry time with the armed target;
if it is more than `TimerOverrunThresholdNs` (10 ms) late, it increments
`lateIrqCountValue`. It then pops expired deadlines one at a time, increments
`overrunCountValue` for each deadline more than 10 ms overdue, and calls the
callback. At most `MaxTimerDrainPerIrq = 32` callbacks run per interrupt; if
work remains after that, the ISR increments `deferredDrainCountValue`, programs
a minimum-count timer to retry, and returns after EOI. That prevents a
self-rescheduling callback from livelocking the kernel in one interrupt handler.

Time stays monotonic across a masked interval because `clockNow()`
(`src/timer.nim:386`) is derived from the TSC delta from `tscBaseValue`, not
from the timer interrupt count. The TSC keeps counting while IF is clear and
the one-shot timer is stopped; when interrupts resume, the handler sees the
real elapsed time and reports the deadline as overdue rather than pretending
it fired on time.

The updated `just test-time` proves all of this:

```text
$ just test-time
  ... build ...
time: KATANA: TIME OK (once) from build/serial-time.bin
```

Inside `runTimeSelfTest()` (`src/timer.nim:537`) it:

1. checks IF is clear, both calibrated rates are in range, the LVT timer is
   unmasked one-shot with `TimerVector`, and no timer is armed yet;
2. runs the deterministic `TimerQueue` unit tests;
3. polls the PIT for four 50 ms rounds with interrupts disabled and checks the
   TSC elapsed time is within 50 ms of 200 ms;
4. schedules a 150 ms callback, sleeps through `waitForInterrupt()`, and checks
   it fired once, elapsed within 100–500 ms, took exactly one timer IRQ (not
   15 periodic ticks), reported no overrun/late IRQ, and left the timer stopped
   with an empty queue;
5. schedules two callbacks, cancels one, reschedules the other, and checks only
   the rescheduled callback ran;
6. schedules a deadline at time zero, calls `timerIdleWaitOnce()`, and checks
   it fired within 100 ms rather than sleeping until a distant timeout;
7. schedules a 20 ms deadline, masks interrupts with `irqLock()` while polling
   the PIT for ~100 ms, unmasks, and checks the callback ran, both
   `overrunCount` and `lateIrqCount` advanced, and monotonic time covered the
   masked interval;
8. schedules a callback that re-queues itself at time zero 40 times and checks
   the bounded drain split it across interrupts (`deferredDrainCount` advanced)
   and the queue ended empty.

On the observed run after the test printed `TIME OK`, GDB showed:

```text
timerIrqCountValue      = 0x6  (6)
lateIrqCountValue       = 0x1  (1)
overrunCountValue       = 0x2a (42)
deferredDrainCountValue = 0x1  (1)
timeCbCount             = 0x1  (1)
timeCbCountA            = 0x0  (0)
timeCbCountB            = 0x1  (1)
drainCbCount            = 0x28 (40)
timerArmed              = false
```

The 42 overruns are explicit and expected: one for the intentionally already-due
deadline at nanosecond zero, one for the masked deadline, and 40 for the
self-rescheduling drain callbacks that deliberately use deadline zero. The test
checks deltas around the masked case rather than requiring a global zero.

### Observing normal tickless boot

Attaching GDB to a normally booted kernel (the `-gdb tcp:127.0.0.1:1234`
QEMU stub, without `-S`) while it sat in `katana_wait_irq` showed:

```text
$eflags                    = 0x246   (IF=1 set by sti before the cli)
irqDepthValue              = 0
irqMaxDepthValue           = 1
timerArmed                 = false
timerArmedTargetNs         = 0
timerIrqCountValue         = 0
overrunCountValue          = 0
lateIrqCountValue          = 0
deferredDrainCountValue    = 0
```

The CPU was parked at the `cli` immediately after `hlt` in `katana_wait_irq`,
with no timer armed and no timer interrupts counted. That is the tickless idle
path: the timer was stopped by `armNextLocked()` because the queue was empty.
COM1 still emitted only the single `KATANA: BOOT OK` line.

## Part C — Measuring interrupts without printing in an ISR

`src/telemetry.nim` holds per-vector counters (`count`, `maxDurationTsc`,
`lastDurationTsc`) and a 32-entry ring of samples
(`vector`, `durationTsc`, `entryTsc`, `exitTsc`). Recording is a fixed number
of stores and never allocates or writes serial output. The ring is overwritten
in place; `telemetryRingSample()` indexes it chronologically without exposing
the wrap arithmetic.

The entry timestamp is captured in assembly before saving the interrupted
GPRs: `katana_isr_common` in `src/boot/isr.S:418` temporarily pushes `rax` and
`rdx`, executes `rdtsc`, stores the combined value in the global
`katana_isr_entry_tsc`, and pops the registers back before the normal frame save
sequence. `katanaExceptionDispatch()` (`src/exceptions.nim:307`) reads that
value, sets interrupt context, calls the handler, then reads the TSC again and
calls `telemetryRecord()` with the vector and both timestamps. Duration
therefore includes dispatch and the handler's EOI work, but not the final GPR
restore or `iretq`. Readers of the telemetry arrays should hold an `IrqGuard`
while copying a consistent snapshot; the handlers themselves only store.

The synthetic burst in `src/irqsafety.nim` resets telemetry, sends 32 self-IPIs
one at a time through `waitForInterrupt()`, and checks the per-vector count,
nonzero max/last duration, ring fill, and the last sample's vector and
timestamp ordering. On the observed run, GDB read:

```text
irqLockCount                 = 0x13 (19)
irqUnlockCount               = 0x13 (19)
irqUnbalancedUnlocks         = 0x1
irqWaitWhileMasked           = 0x1
irqWaitInIrq                 = 0x0
irqEoiViolations             = 0x1
irqDuplicateRegistrations    = 0x1
irqExceptionRegistrations    = 0x1
irqNestedIrqEntries          = 0x0
irqWhileLockedEntries        = 0x0
totalSamplesValue            = 0x20 (32)
safetyIpiCount               = 0x20 (32)
vectorStats[0x21]:
  count           = 0x20 (32)
  maxDurationTsc  = 0xf2d (3,885)
  lastDurationTsc = 0x5a3 (1,443)
```

With the observed TSC of `0xdc4c425b` (3,695,985,243 Hz), those durations are
about 1.05 µs maximum and 0.39 µs for the last sample. They are measured in
QEMU with emulated timers, so treat them as sanity evidence that the path is
short and observable, not as hardware latency claims.

## Reproducible checks

New and updated targets in `justfile`:

```text
$ just test-irqsafety
irqsafety: KATANA: IRQSAFE OK (once) from build/serial-irqsafety.bin

$ just test-time
time: KATANA: TIME OK (once) from build/serial-time.bin

$ just test-interrupts
  ok    variant 1: 'KATANA: INTR OK' once, halted (build/serial-intr-1.bin)
  ok    variant 2: 'KATANA: IRQ 48 UNHANDLED' once, halted (build/serial-intr-2.bin)
interrupts: all variants passed
```

`just check` still builds, verifies the ELF contract (`just check-elf`), and
boots to exactly one `KATANA: BOOT OK` line. The earlier milestone tests
(`just test-exceptions`, `just test-memory`, `just test-paging`) also still
pass unchanged; they now run with the TSC timebase initialized and no periodic
timer interrupts.

## What this milestone verified and what it did not

Verified under QEMU q35 / OVMF with the pinned toolchain:

- nested `IrqGuard`s restore the outer IF state and report depth;
- deliberate unbalanced unlock, wait-while-masked, EOI-outside-handler,
  exception-vector registration, and duplicate registration increment their
  audit counters without corrupting guard depth or hanging;
- handlers see interrupt context with IF clear and guard depth zero;
- self-IPI telemetry increments per-vector count/max/last duration and fills
  the ring without producing serial output;
- TSC and LAPIC frequencies calibrate against polled PIT channel 2 and fall in
  their accepted ranges; TSC elapsed time agrees with a polled PIT interval;
- the deadline queue is deterministic under capacity, cancel, update, tie,
  near-overflow, and token-wrap tests;
- a 150 ms deadline fires once via one-shot APIC timer after tickless idle;
- cancel/reschedule suppress the cancelled callback and re-time the other;
- an already-due deadline wakes immediately from `sti; hlt`;
- masking interrupts past a deadline still advances monotonic uptime and
  increments overrun/late counters when the interrupt resumes;
- the bounded drain defers work beyond 32 callbacks per interrupt;
- normal boot has IF set in the idle loop with the timer stopped and zero
  timer IRQs, and emits only the single boot line.

Not verified or deliberately out of scope: capability-style IRQ
ownership/revocation, deferred-work queues or kernel threads, device IRQs
through I/O APIC/MSI/MSI-X, storm auto-masking/coalescing policy, HPET/RTC or
clock-source switching, wall-clock time, SMP/per-CPU state, preemption or
context switching, user mode, and FP/SIMD save/restore. Calibration assumes
QEMU's TSC is steady and monotonic; a future clock-source abstraction must
validate CPUID invariant-TSC support before trusting `rdtsc` on real hardware.

## Summary

1. `irqLock()`/`irqUnlock()` in `src/exceptions.nim` implement nesting-aware
   interrupt masking with saved outer IF and an audit struct; `waitForInterrupt`,
   `apicEoi`, and `registerIrqHandler` enforce their parts of the contract.
2. `src/timerqueue.nim` is a pure fixed-capacity deadline queue; `src/timer.nim`
   calibrates the TSC and LAPIC timer from PIT channel 2, programs one-shot APIC
   deadlines, sleeps ticklessly, and accounts for late IRQs and overdue
   callbacks while keeping time monotonic from the TSC.
3. `src/telemetry.nim` and the assembly entry timestamp in `src/boot/isr.S`
   record per-vector ISR counts/durations and a bounded ring; a 32-IPI burst
   and explicit audit counters make the interrupt contract testable.
4. `just test-irqsafety`, the updated `just test-time`, and all earlier
   milestone tests pass with exact serial line-count assertions.

## Things to try

- Set a deadline 10 seconds in the future. The 32-bit APIC initial count at
  ~1 GHz tops out near 4.3 seconds, so the handler must re-arm at least twice.
  Watch `timerIrqCountValue` rise without the callback firing until the full
  delay: how does `timerArmedTargetNs` distinguish a chunk expiry from a late
  IRQ?
- Change `MaxTimerDrainPerIrq` from 32 to 4 and rerun `just test-time`. How
  many timer IRQs and deferred-drain events does the 40-callback test produce?
- Replace the TSC-derived `clockNow()` with a counter incremented only in
  `timerIrq()` and rerun the masked-deadline test. Which assertion catches the
  lost interval first?
- Add a deliberate nested-interrupt attempt inside a handler and check how
  `irqNestedIrqEntries` changes; then decide whether the audit should halt
  immediately or only record for debug builds.
