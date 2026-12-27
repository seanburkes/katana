# 11 — Notification policy and completion observability

## The question

After milestone 10, Katana had two working ways to wait for a virtio-blk
completion: spin on `used.idx` (`vbmPoll`) or sleep on an MSI-X interrupt and
drain deferred work (`vbmInterrupt`). Both completed reads and writes, but the
driver could not answer a simple engineering question:

> Which one should this queue use, and how would we know?

"The poll loop works" and "the interrupt path works" are not measurements.
Polling burns CPU while the device is busy but observes a fast completion with
almost no latency. An interrupt lets the CPU sleep but adds delivery,
top-half, deferred-queue, and wakeup time. A real block driver often wants a
middle setting: poll for a short while because the completion is probably
close, then arm the interrupt and sleep rather than spinning forever. And to
choose or tune any of those policies you need counters: when was the request
submitted, how long did it take to complete, how many spins or interrupts did
that take, and where did the time go?

This milestone keeps one submit/complete driver API, adds a static `hybrid`
policy, and records bounded, allocation-free completion statistics for every
mode.

## Policy is a state machine, not an `if` in the spin loop

The policy logic lives in `src/notifymodel.nim`, intentionally separated from
hardware. That separation matters for two reasons. First, the policy is easy
to test deterministically with an injected clock instead of hoping QEMU
completes at the useful moment. Second, the driver's interrupt path should not
be duplicated three times for three modes.

The core is a small state machine:

```
notifyBeginRequest(mode, pollBudget)
        |
        +-- poll      --> nphPollWindow  (polls until completion)
        +-- interrupt --> nphInterruptWait
        +-- hybrid    --> nphPollWindow if budget > 0, else nphInterruptWait

notifyStep(state, completed):
  completed?                    --> nphComplete, path = poll | interrupt
  in interrupt wait?            --> ndWaitInterrupt
  in poll window:
    hybrid and spins >= budget  --> nphInterruptWait, ndWaitInterrupt
    otherwise                   --> count one spin, ndPoll
```

`notifyBeginRequest()` and `notifyStep()` are at `src/notifymodel.nim:106` and
`src/notifymodel.nim:121`. A `NotifyState` carries the selected mode, phase,
budget, spins consumed, and the path that actually observed the completion.
Notice that `path` is assigned when completion is observed, not when the
request starts. A hybrid request that completes during the poll window reports
`npPoll`; one that exhausts its budget and then completes in interrupt wait
reports `npInterrupt`. That distinction is what makes the live counters
honest.

The budget is explicit at initialization:
`DefaultHybridPollBudget` is 4096 spins in `src/notifymodel.nim`, and
`virtioBlkInit()` takes an optional `hybridPollBudget` (`src/virtioblk.nim:288`).
Tests pass `0` to force the hybrid fallback path immediately and a large
number to force the poll path. There is deliberately no runtime switching yet:
the mode is fixed for a device instance, so a test can prove one policy at a
time without a feedback loop hiding which decision fired.

`waitRequest()` in `src/virtioblk.nim:573` drives this state machine. In the
poll window it calls `notifyStep(state, virtioBlkDeviceCompleted(d))`; on
`ndComplete` it records the spins and calls `observeCompletion(d, npPoll)`. If
the state machine transitions to interrupt wait, it records the poll spins and
enters the same loop used by interrupt mode: drain deferred work, then
`waitForInterruptUnless()` until the deferred completion marks the request
done. Poll mode's old bounded spin limit survives as the timeout check while
the state machine stays in the poll window.

The notification itself also moved behind a tiny queue-contract helper:
`virtioQueueNotify()` in `src/virtio.nim:262` writes the queue notify address
using the transport's multiplier, so `prepareRequest()` no longer pokes a raw
MMIO address.

## Counting without an allocator or an ISR printf

`NotifyStats` in `src/notifymodel.nim:31` is a plain value object with fixed
fields and an `array[8, uint64]` latency histogram. There are no sequences,
strings, or dynamic allocations. The recording helpers are pure procedures
(`notifyElapsed`, `notifySatAdd`, `notifyRecordRequest`,
`notifyRecordPollSpins`, `notifyRecordCompletion`, and friends in
`src/notifymodel.nim:69` onward), which means the same code that updates live
counters is also the code tested by the model suite.

The live device keeps one `NotifyStats` and updates it from three places:

- **Submit** — `prepareRequest()` (`src/virtioblk.nim:436`) clears the
  per-request `last*` fields and records the submit timestamp just before
  publishing `avail.idx` and notifying the device.
- **Top half** — `virtioBlkIrqTopHalf()` (`src/virtioblk.nim:261`) increments
  the interrupt count, reads the device ISR, enqueues the deferred completion,
  and records the top-half duration from the assembly-captured ISR entry TSC
  (`irqEntryTsc()`) to the end of the handler. Only scalar stores and the
  deferred enqueue happen here; there is no formatting or allocation in
  interrupt context.
- **Completion** — `observeCompletion()` (`src/virtioblk.nim:505`) records the
  completion timestamp, used index, path, error flag, request latency, and
  histogram bucket. The deferred callback in interrupt/hybrid modes
  (`src/virtioblk.nim:229`) additionally records
  interrupt-entry-to-deferred-completion latency and, when the caller actually
  slept in `waitForInterruptUnless()`, the wake-to-completion interval.

A few details keep the counters from lying:

- `notifyElapsed(start, stop)` clamps reversed timestamps to zero instead of
  underflowing a `uint64`.
- Counter increments use `notifySatAdd()` so a long-lived kernel cannot wrap a
  count into "no activity".
- Histogram buckets are fixed upper bounds from 1,000 through
  10,000,000,000 TSC cycles; an out-of-range sample is ignored and counted in
  `histogramSkipped` rather than indexing past the array.
- `notifyRecordRequest()` zeroes the per-request `last*` fields, so a poll-mode
  request visibly reports zero top-half and interrupt-to-deferred time instead
  of stale numbers from the previous mode.
- `virtioBlkNotifySnapshot()` (`src/virtioblk.nim:669`) copies the structure
  under `irqLock()`, giving readers a consistent snapshot without letting them
  race a top-half update.

## What the self-test actually proves

`src/notifytest.nim` has two variants, selected by the existing
`KatanaNotifyTest` build define mechanism in `src/kernel.nim:110` and run by
`tools/boot/test-notify.sh` (`just test-notify`).

Variant 0 is completely deterministic. `testPolicyModel()`
(`src/notifytest.nim:49`) proves:

- a hybrid request with budget 3 returns `ndPoll` three times, then
  `ndWaitInterrupt`, and reports `npInterrupt` only if completion arrives after
  the transition;
- a completion before budget expiry reports `npPoll`;
- a zero budget starts directly in interrupt wait;
- poll mode keeps returning `ndPoll` until completion and its spin counter
  saturates;
- interrupt mode waits until its completion is observed.

`testCounterModel()` (`src/notifytest.nim:108`) injects timestamps to prove
elapsed clamping, saturating counts, histogram boundaries and out-of-range
skipping, request reset semantics, path counting, timeout/error increments, and
the snapshot invariant that no recorded duration is negative or larger than its
maximum.

Variant 1 runs live virtio-blk over the disposable 1 MiB disk in four
configurations (`runLiveTests()`, `src/notifytest.nim:384`):

| Configuration | Init arguments | Expected observation |
| :--- | :--- | :--- |
| `poll` | `vbmPoll` | poll path, zero interrupts, no IRQ/MSI-X claimed |
| `interrupt` | `vbmInterrupt` | interrupt path, nonzero IRQ/top-half/deferred timings |
| `hybrid-poll` | `vbmHybrid`, 50,000,000 budget | poll path, zero interrupts, zero fallbacks |
| `hybrid-fallback` | `vbmHybrid`, 0 budget | interrupt path, one fallback per request |

For each configuration, `runLiveMode()` (`src/notifytest.nim:279`) initializes a
fresh device, reads sector 0, writes and reads back a signature at sector 1,
checks the lease authority state (`3` queue frames, `2` leased request/data
frames) after each step, validates the snapshot in `checkSnapshot()`
(`src/notifytest.nim:216`), prints one `NOTIFY:` diagnostic line, shuts the
device down, and requires zero remaining DMA leases, released IRQ/MSI-X state,
and no pending device vector.

## Observed output

`just test-notify` on this host (QEMU/OVMF, single CPU) printed:

```
  ok    model: KATANA: NOTIFY OK (once) from build/serial-notify-0.bin
  ok    virtio-modes: KATANA: NOTIFY OK (once) from build/serial-notify-1.bin
notify: all variants passed
```

The live serial capture on that boot contained:

```
KATANA: BOOT OK
NOTIFY: model ok
NOTIFY: start poll
NOTIFY: mode=poll path=poll req=3 done=3 err=0 timeout=0 spins=547 intr=0 fallback=0 topTsc=0 irqToDefer=0 wakeToComp=0 maxReq=1079697 hist0=0 hist=3
NOTIFY: start interrupt
NOTIFY: mode=interrupt path=interrupt req=3 done=3 err=0 timeout=0 spins=0 intr=3 fallback=0 topTsc=28527 irqToDefer=54464 wakeToComp=10878 maxReq=402136572 hist0=0 hist=3
NOTIFY: start hybrid-poll
NOTIFY: mode=hybrid-poll path=poll req=3 done=3 err=0 timeout=0 spins=414 intr=0 fallback=0 topTsc=0 irqToDefer=0 wakeToComp=0 maxReq=6937981 hist0=0 hist=3
NOTIFY: start hybrid-fallback
NOTIFY: mode=hybrid-fallback path=interrupt req=3 done=3 err=0 timeout=0 spins=0 intr=3 fallback=3 topTsc=11211 irqToDefer=24716 wakeToComp=6105 maxReq=6388050 hist0=0 hist=3
KATANA: NOTIFY OK
```

The numbers vary from boot to boot under QEMU, so treat one line as an
observation, not a benchmark. The shape is what the milestone asserts: poll
and hybrid-poll show `intr=0` and zero interrupt timings; interrupt and
hybrid-fallback show nonzero top-half, interrupt-to-deferred, and
wake-to-completion times; hybrid-fallback reports `fallback=3`, one for each
of its three requests; and the histogram always holds one sample per completed
request (`hist=3`, all in this run's non-zero bucket so `hist0=0`).

The host-side script checks the disposable disk after variant 1, verifies the
`KATANA-NOTIFY-11` signature and untouched sectors 0 and 7, requires exactly
one `KATANA: BOOT OK` and one `KATANA: NOTIFY OK`, and requires the four mode
diagnostic lines. Existing `just test-hw` and `just test-irq` suites remain
green afterwards.

## What this milestone did and did not verify

Verified under QEMU/OVMF:

- The pure model transitions and counter invariants above, with injected
  timestamps and no hardware dependencies.
- All four live block configurations complete reads/writes with matching
  host-side disk data, consistent snapshot invariants, zero leaked DMA leases,
  and clean IRQ/MSI-X teardown.
- Poll and hybrid-poll exercise the poll path with no interrupt handler
  invocation; interrupt and hybrid-fallback exercise the owned-IRQ/deferred
  path; the zero-budget hybrid counts one fallback per request.

Deliberately not verified:

- Dynamic switching or a DPAS-style latency heuristic: the mode and budget are
  chosen at init and never change.
- A live timeout or device-error injection: timeout/error counters are proven
  by the injected-clock model, not by forcing a stalled QEMU device.
- Real hardware, SMP, multiple vectors/queues, multi-inflight requests, or
  host-load contention. The live waits run with IF clear on one CPU, as in
  milestone 10, so the interrupt timestamp is a single-CPU observation rather
  than a latency distribution.
- A full benchmark comparing modes; the summary is an observability
  substrate, not a claim that one policy wins.

## Summary

1. `src/notifymodel.nim` defines the pure poll/interrupt/hybrid state machine
   and allocation-free `NotifyStats` counters, saturating additions, clamped
   elapsed time, and a fixed latency histogram.
2. `src/virtioblk.nim` adds `vbmHybrid` with a configured poll budget and a
   shared `waitRequest()` path that uses the model for poll/hybrid decisions,
   records submit/top-half/completion/interrupt/wake timings, and exposes an
   IRQ-safe `virtioBlkNotifySnapshot()`.
3. `src/virtio.nim` centralizes queue notification address arithmetic.
4. `src/notifytest.nim` and `tools/boot/test-notify.sh` (`just test-notify`)
   prove the model deterministically and run live poll, interrupt,
   hybrid-poll, and hybrid-fallback virtio-blk tests over a disposable disk.

## Things to try

- Give `hybridPollBudget` a small nonzero value (say 64) and see how often the
  live QEMU completion still lands in the poll window. What would you need to
  change in the test to make both outcomes deterministic?
- Compare `maxReq` for `interrupt` across ten boots. Which part of the request
  path contributes the largest variation, and what would you instrument next
  — submit-to-notify, notify-to-ISR, or ISR-to-wake?
- Add a synthetic clock to `notifytest.nim` that feeds a model request through
  the same recording helpers without hardware. Can you derive the four live
  `path=` summaries purely from injected timestamps, and where does the model
  still rely on the driver to choose the path?
- What should happen to `hybridFallbackCount` when a hybrid request is retried
  after an early IRQ? Decide whether a retry is a new fallback decision or part
  of the same one, then encode the answer in the model test.
