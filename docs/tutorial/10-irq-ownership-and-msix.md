# 10 — IRQ ownership, MSI-X, and deferred completion

## The question

In milestone 08, virtio-blk proved the queue protocol by polling `used.idx`.
Polling is honest: the driver asks "are you done?" in a bounded loop, and the
device answers through shared memory. It is also expensive, and it cannot
sleep. The next question is the asynchronous version:

> How does a device tell the CPU that a request completed without the CPU
> spinning, and how do we keep the interrupt handler from doing work that is
> unsafe or unbounded?

The trap for a first interrupt implementation is thinking that
`registerIrqHandler(vector, fn)` is the whole answer. It is not. A vector is a
scarce hardware resource. Two devices might route to the same ID if nobody owns
the allocation. A handler can be installed before the device is ready, or left
installed after the device is gone. The handler itself is running in an
interrupt context with maskable interrupts off; if it does too much, it
directly delays every other interrupt and every scheduling decision. And if
the handler frees DMA frames or touches shared state that a task is using,
you have moved the concurrency problem from the device queue into the CPU.

This milestone separates four things that are easy to collapse into one
handler:

1. **Ownership** — which subsystem owns which external vector, and is the
   vector masked or active?
2. **Notification** — how does MSI-X route one virtio-blk queue to a specific
   local APIC vector?
3. **Top-half acknowledgement** — what is the minimum work the interrupt
   handler must do before EOI?
4. **Deferred completion** — what work must wait until a task context, and how
   does a sleeping task get woken without losing an interrupt?

We added `src/irq.nim`, `src/msix.nim`, and `src/deferred.nim`, extended
`src/pci.nim`, `src/exceptions.nim`, and `src/apic.nim`, and taught
`src/virtioblk.nim` a second notification mode while keeping poll mode as the
reference path.

## Why a vector registration is not ownership

Before this milestone, `src/exceptions.nim` stored one raw handler per vector
in `irqHandlers[vector]`. `registerIrqHandler()` refused duplicate non-nil
entries, and handlers called `apicEoi()` themselves. That was enough for the
timer, self-IPIs, and the spurious-vector handler because their lifetimes were
static and their setup was centralized.

It is not enough for a device queue:

```
bare vector:
  registerIrqHandler(vector, fn)
        |
        +--> who owns this vector?        nobody knows
        +--> is the source masked?        nobody knows
        +--> who sends EOI?               the handler, hopefully once
        +--> can a new device reuse it?   only after manual unregister
        +--> what if it fires while masked? unhandled IRQ -> halt
```

So `src/irq.nim` introduces a small, fixed ownership table. A vector in the
pool `0x40..0x5F` (`IrqVectorFirst`/`IrqVectorCount`, `src/irq.nim:16-17`) is
claimed by a handle containing a slot number and an epoch. The slot moves
through three states:

```
   irqAlloc(owner, handler, ctx, maskHook)
              |
              v
      +---------------+
      | irqStateMasked| <---------+ irqMask()
      +---------------+          |
              | irqUnmask()      |
              v                  |
      +---------------+          |
      | irqStateActive| ---------+
      +---------------+
              | irqRelease() only when masked
              v
      +---------------+
      |  irqStateFree |  (vector may be reused; slot epoch increments)
      +---------------+
```

`irqAlloc()` (`src/irq.nim:152`) refuses a nil handler, refuses a second live
claim by the same owner (`ieOwnerBusy`), finds a free slot and the lowest free
vector, installs one shared trampoline `irqDispatch` through the existing
low-level `registerIrqHandler`, and returns a handle. The new object starts
**masked**: hardware may have asserted an interrupt before the driver was
ready, and the ownership layer should not dispatch it yet.

Unmask is a separate step (`irqUnmask`, `src/irq.nim:202`) so the caller can
install the handler, configure the device, and enable `DRIVER_OK` first. If a
mask/unmask hook was registered, the hook runs on the transition and its
failure leaves the state unchanged. In virtio-blk that hook writes the MSI-X
vector's mask bit; in the model self-test it is a counter and failure injector.
A release while active is refused with `ieMustMask`; the caller must mask the
source first. Release unregisters the low-level handler, clears the vector from
the lookup table, and keeps the slot epoch so a stale handle cannot touch a
future owner:

```
old handle = {slot=0, epoch=1}
     release, allocate new owner:
new handle = {slot=0, epoch=2}
     old handle used again:
       irqStateFree / epoch mismatch -> ieStaleHandle
```

The trampoline `irqDispatch` (`src/irq.nim:113`) is the only low-level handler
installed for these vectors. It looks the vector up in `slotByVector`, calls
the owner's top-half handler with its context only if the slot is active, and
sends EOI through `apicEoi()` after the handler returns. That makes the EOI
contract sit in one place. If an interrupt arrives while the slot is masked or
is not owned at all, the dispatcher does not call the device handler; it counts
a masked or unowned delivery and still sends EOI so the local APIC does not
stay in service.

The audit record (`IrqOwnershipAudit`, `src/irq.nim:270`) records allocation,
release, mask/unmask counts, refused duplicate owners, stale handles, bad
states, hook failures, masked deliveries, handler calls, and top-half duration
in TSC ticks. The self-test uses those counters rather than only checking
return codes, so a silently wrong path becomes visible.

## Deferred work and the lost-wakeup window

Even a correctly owned vector still needs a policy for *when* the real work
runs. The virtio-blk completion path wants to read the used ring, complete DMA
lease chain references, validate the status byte, copy 512 bytes, and wake
whoever is waiting. Doing that inside the top half would make the ISR depend on
memory state and wakes/task operations, and would lengthen the interrupt-off
window.

`src/deferred.nim` provides one bounded queue:

```
   ISR / top half                         task context
        |                                      |
  deferredEnqueue(cb, ctx, tsc)          deferredDrain(max)
        |                                      |
        v                                      v
  +---------------------------------------------+
  | fixed array capacity 16, head/tail/count    |
  | item = { callback, ctx, enqueueTsc }        |
  +---------------------------------------------+
        |                                      |
        +-- full -> return false,               +-- pop under irqLock,
            overflowCount++                        unlock, run callback
```

`deferredEnqueue` (`src/deferred.nim:45`) validates the callback, takes the IRQ
guard, rejects a full queue with an overflow counter instead of allocating or
blocking, stores the timestamp supplied by the caller (or `readTsc()`), and
wakes any task blocked on the queue with the existing `taskWakeAll` primitive.
`deferredDrain` (`src/deferred.nim:70`) refuses to run in interrupt context — a
refusal that the self-test deliberately triggers from an IRQ handler — pops one
item at a time under the lock, releases the lock, and invokes the callback with
the enqueue timestamp.

The task-side wait is `deferredBlockUntilWork()` (`src/deferred.nim:102`). It
takes the IRQ guard, blocks the current task on the queue address while empty,
and rechecks after every wake, so an enqueue cannot slip between the empty
check and the block.

There is a second lost-wakeup window in the caller that waits on a device
completion. Suppose a task checked "request done?" with interrupts enabled,
and the completion interrupt arrived immediately before `sti; hlt`. The task
would then halt waiting for an interrupt that already ran. `waitForInterruptUnless`
(`src/exceptions.nim:210`) closes that window:

```
  let flags = cli()                 // maskable interrupts off
  if ready(ctx): restore(flags); return true
  sti; hlt; cli                    // atomic open window; pending IRQ wakes hlt
  restore(flags)
```

The predicate runs with interrupts already masked, so either it sees the work
from an earlier interrupt or the CPU cannot miss the next one. In virtio-blk
interrupt mode, the predicate is "request done or deferred queue non-empty";
the wait loop both drains deferred work and sleeps in this window.

One subtlety in this milestone: the boot self-tests run with IF clear, and the
deferred queue worker test uses cooperative `taskYield()`. The atomic wait
helper is written for the IF-set task case too, but the live virtio-blk test
still exercises it from the boot task with IF clear. A full scheduler-integrated
blocking I/O wait is left for later.

## MSI-X: one queue, one vector

PCI INTx is a level-triggered pin that must be routed through an I/O APIC.
Katana does not have an I/O APIC path. MSI-X is the device-native alternative:
a function exposes a table of vectors; the driver writes a message address and
message data into one entry, unmasks it, and enables MSI-X. The device writes
that message to the local APIC when the queue wants attention.

The PCI capability (ID `0x11`) contains:

- a 16-bit message control field: table size (`N-1` in bits 10:0), function
  mask (bit 14), and MSI-X enable (bit 15);
- a 32-bit table field: BAR index (bits 2:0) and 8-byte-aligned offset within
  that BAR;
- a 32-bit PBA field: BAR index and offset for the pending-bit array.

`pciGetMsixCapability()` (`src/pci.nim:435`) walks the capability chain with
the same bounds/cycle checks as the virtio capability walker and validates the
BIR fields. For QEMU's `virtio-blk-pci`, `info qtree` reports `vectors = 2`
and `bar 1: mem [0xffe]`; the test observes:

```text
IRQ: msix vectors=2 tableBir=1 tableOff=0x00000000
```

`src/msix.nim` maps only the pages that cover the table. It cannot use the
virtio transport's BAR VAs because the MSI-X table may be in a different BAR
(here BAR 1 while the virtio capabilities live in BAR 4). The mapping uses a
per-BDF base:

```
   MsixVaBase = 0x0000005400000000
   slot       = (bus << 8) | (dev << 3) | fn
   mapVa      = MsixVaBase + slot * 0x10000
```

Each 16-byte table entry is:

```
  offset +0  : message address low 32 bits
  offset +4  : message address high 32 bits
  offset +8  : message data 32 bits
  offset +12 : vector control (bit 0 = mask)
```

For an xAPIC on the BSP with APIC ID 0, the message address is
`0xFEE00000 | (dest_id << 12)` and the data is the vector number. QEMU's
observed programmed entry is:

```text
IRQ: msix entry addr=0xfee00000 data=0x40
```

`msixProgramVector` (`src/msix.nim:145`) masks the entry first, writes the
address/data words, reads them back, and leaves the vector masked. Only
`irqUnmask` calls the mask hook to clear the mask bit. `msixEnable`
(`src/msix.nim:194`) sets the function enable bit and clears the function mask
bit; `msixDisable` (`src/msix.nim:211`) sets the function mask and clears
enable. On x86, the virtio driver also sets the PCI command Interrupt Disable
bit (bit 10) so the legacy INTx pin cannot generate an interrupt while MSI-X is
in use.

## Wiring virtio-blk's interrupt mode

Virtio-blk now has an explicit mode (`vbmPoll` default, `vbmInterrupt` opt-in,
`src/virtioblk.nim:41`). Poll mode is unchanged as the reference path: the same
five leased frames, the same three-descriptor chain, the same used-ring spin.
Interrupt mode adds the resources and ordering:

```text
  reset status=0 ------------------------------------+
  ACK, DRIVER                                       |
  negotiate VIRTIO_F_VERSION_1                      |
  select queue 0, set qsize                         |
  msixOpen() -> map table, validate BAR/cap         |
  irqAlloc(owner=virtioBlk, handler=topHalf,        |
           ctx=addr dev, maskHook=msixMask)         |
  msixProgramVector(vector 0, dest=APIC ID, data=IRQ vector)  // remains masked
  write queue_msix_vector = 0, read back == 0       |
  write msix_config = 0xFFFF, read back == 0xFFFF   |
  write queue desc/avail/used, enable queue         |
  publish ring lease authority (Queued)             |
  status FEATURES_OK -> read back                   |
  PCI command: Memory|BusMaster|InterruptDisable    |
  msixEnable()                                      |
  status DRIVER_OK -> read back                     |
  ready = true                                      |
  irqUnmask() -> mask hook clears table mask bit    |
```

The ordering matters. The handler is installed before any interrupt can be
delivered, the table entry is programmed while masked, the queue vector is
configured and read back before `DRIVER_OK`, and the vector is unmasked only
after the device is ready. If anything fails, `cleanupFailedInit` masks the IRQ
(if active), disables MSI-X, resets and confirms retirement on the frames,
releases the IRQ object, unmaps the MSI-X table, frees frames, and restores the
PCI command register through `virtioTransportClose`.

The top half (`virtioBlkIrqTopHalf`, `src/virtioblk.nim:239`) does exactly
what the research target asks:

1. read the entry timestamp captured at ISR entry (`irqEntryTsc`);
2. read the virtio ISR status byte (`virtioIsrRead`), which acknowledges the
   device's interrupt and clears it;
3. record counters and check whether a request is pending;
4. enqueue one deferred completion item with the device pointer and entry
   timestamp;
5. return; `irqDispatch` sends EOI.

It does not read the used ring, complete leases, copy data, or wake the caller.
The disassembly confirms the shape: the top-half body in the final kernel is
about 0x97 bytes, calls `katana_mmio_read8` and `deferredEnqueue`, and returns.

The deferred callback (`virtioBlkDeferredComplete`, `src/virtioblk.nim:214`)
runs in task context. It calls `observeCompletion`
(`src/virtioblk.nim:474`), which observes the used index with acquire ordering,
reads the used entry, completes the DMA lease references for the request and
data frames, validates status and used length, and marks the request done.
`virtioBlkWaitCompletion` waits without polling the used ring in interrupt
mode: it drains deferred work, then waits on the interrupt-or-done predicate.
If the deferred path runs before the used index is visible, it re-enqueues the
item with the original timestamp instead of claiming a false completion.

The request API is split into `virtioBlkSubmitReadSector` /
`virtioBlkSubmitWriteSector` and `virtioBlkWaitCompletion`, with
`virtioBlkReadSector`/`virtioBlkWriteSector` as submit-plus-wait wrappers.
That seam is what lets the test create a masked in-flight request and inspect
`virtioBlkDeviceCompleted` before unmasking.

## Teardown, pending interrupts, and the races that matter

A completion interrupt can arrive at awkward times. The milestone handles two
specific races in the live driver and tests them.

**Completion before unmask.** The test masks the vector with
`virtioBlkMaskCompletionIrq`, submits a read, and spins on the used ring until
the device has completed (`waitDeviceCompleted`). The request is still pending
because no interrupt has been delivered. Unmasking the vector lets the pending
MSI-X state generate the interrupt; the top half runs once and the deferred path
completes the request exactly once. If the driver had polled while masked and
freed the chains early, or if unmasking lost the pending event, this test would
fail.

**Pending interrupt at reset / masked teardown.** With IF clear, the test
submits another read and waits until the device has completed and the local
APIC IRR bit for the vector is set (`apicVectorPending`, `src/apic.nim:245`).
The interrupt was posted but not delivered because the CPU had interrupts
masked. Then `virtioBlkShutdown` runs:

```
  ready = false
  irqMask()                     -> MSI-X table mask bit set, IRQ state masked
  msixDisable()                 -> function mask set, enable clear
  reset status=0, read back 0   -> confirm DMA lease retirement barrier
  requestPending = false
  deferredDrain()               -> any item already queued sees ready=false
  while apicVectorPending():    -> deliver it while IRQ is masked; dispatch
       waitForInterruptUnless()    counts masked IRQ and sends EOI, no handler
  irqRelease()                  -> unregister vector handler, free slot
  msixClose()                   -> unmap table
  releaseFrames()
  virtioTransportClose()        -> restore PCI command, unmap BARs
```

The pending MSI is still in the local APIC when reset happens; reset does not
clear it. The shutdown path acknowledges it while the IRQ object is masked and
quiesces the IRR before releasing the handler, so a later `sti` cannot deliver
it to an unregistered vector and halt the kernel. The test checks that
`maskedIrqCount` increased, `releaseCount` increased, leases are zero, and the
vector is not pending afterward.

There is also an explicit masked-vector teardown case on the reinitialized
device: mask the vector, let the device complete a read while masked, then shut
down without ever unmasking. MSI-X pending state is discarded by disable/reset,
leases return to zero, and the next init can reuse the vector.

## Observed evidence

Reproducible commands from the milestone worktree:

```sh
just check
just test-irq
just test-hw
just test-all
```

Observed output from `just test-irq`:

```text
$ just test-irq
  ok    ownership-deferred: KATANA: IRQ OK (once) from build/serial-irq-0.bin
  ok    msix-virtio-blk: KATANA: IRQ OK (once) from build/serial-irq-1.bin
irq: all variants passed
```

The serial lines around the markers:

```text
--- build/serial-irq-0.bin
KATANA: BOOT OK
IRQ: ownership and deferred wake latency tsc=598512
KATANA: IRQ OK

--- build/serial-irq-1.bin
KATANA: BOOT OK
IRQ: msix vectors=2 tableBir=1 tableOff=0x00000000
IRQ: msix entry addr=0xfee00000 data=0x40
IRQ: virtio vector=64 isr=0x01 topTsc=10619 irqToDeferTsc=17686 deferCount=4
KATANA: IRQ OK
```

Those numbers are real TSC deltas from the run: `topTsc=10619` is the ISR
dispatch plus top-half duration, `irqToDeferTsc=17686` is entry-to-deferred
completion, and `deferCount=4` is the four completions from the initial
read/write/readback sequence. The ownership/deferred variant measures a
worker wake-to-run latency of 598,512 TSC ticks after the self-IPI; the exact
number varies with QEMU scheduling.

QEMU itself agrees that the MSI arrived as vector `0x40`. Running the hardware
variant with `-d int -D build/int.log` produced lines such as:

```text
104: v=40 (IRQ) e=0000 i=0 cpl=0 IP=0008:ffffffff800010ae pc=ffffffff800010ae SP=0010:ffff80000bbbeb98 ...
```

`addr2line -e build/kernel.elf -f 0xffffffff800010ae` reports
`katana_wait_irq` (`src/boot/apic.S:221`), which is where the test was halted
waiting for each MSI when interrupts were enabled only inside the atomic wait.

Actual symbols and section sizes from the final kernel build:

```text
$ nm build/kernel.elf | grep -E 'irqDispatch|irqAlloc|irqUnmask|irqRelease|msixOpen|msixProgramVector|deferredEnqueue|deferredDrain|virtioBlkIrqTopHalf|virtioBlkDeferredComplete|virtioBlkInit|virtioBlkShutdown'
ffffffff8000a8c0 t irqDispatch__irq_u150
ffffffff8000a9f0 t irqAlloc__irq_u217
ffffffff8000aed0 t irqUnmask__irq_u329
ffffffff8000a3a0 t irqRelease__irq_u365
ffffffff80010eb0 t msixOpen__msix_u68
ffffffff800111a0 t msixProgramVector__msix_u173
ffffffff80006bf0 t deferredEnqueue__deferred_u31
ffffffff80006d00 t deferredDrain__deferred_u76
ffffffff8001a610 t virtioBlkDeferredComplete__virtioblk_u217
ffffffff8001a6c0 t virtioBlkIrqTopHalf__virtioblk_u245
ffffffff8001a780 t virtioBlkInit__virtioblk_u251
ffffffff8001b1a0 t virtioBlkShutdown__virtioblk_u588

$ readelf -SW build/kernel.elf | grep -E ' \.text | \.rodata | \.data | \.bss '
  [ 2] .text   PROGBITS ffffffff80001000 002000 01af29 ...
  [ 3] .rodata PROGBITS ffffffff8001c000 01d000 00bdd0 ...
  [ 4] .data   PROGBITS ffffffff80028000 029000 000029 ...
  [ 5] .bss    NOBITS   ffffffff80028030 029029 061a28 ...
```

`just check` still reports the same ELF contract: 4 `PT_LOAD` segments, no
undefined symbols, no TLS, no FP/SIMD register operands, and the same five
Limine request blocks. `just test-hw` still passes with `KATANA: VIRTIO OK`
for the polled reference path, and `just test-all` remains green.

## What this milestone verified and what it did not

Verified under QEMU/OVMF:

- The ownership layer refuses duplicate owner claims, bad handles, stale
  handles, double unmask/mask, release while active, and failed mask/unmask
  hooks; masked deliveries do not call the owner handler and still produce EOI;
  a released vector is reused with a new epoch.
- The deferred queue rejects a nil callback and a 17th item in a full capacity-16
  queue, preserves FIFO order and nonzero timestamps, refuses drain from
  interrupt context, and wakes a blocked worker task; callbacks run in that
  worker's task context with a nonzero wake-to-run delay.
- QEMU's virtio-blk MSI-X capability reports two vectors, table BAR 1 at offset
  0; the programmed entry reads back address `0xfee00000` and data `0x40`, the
  virtio ISR reports `0x01`, and QEMU's interrupt trace shows `v=40`.
- Interrupt-mode read/write data matches the host disk check; the completion-
  before-unmask and pending-at-teardown cases complete or quiesce without
  unhandled interrupts; masked-vector teardown discards pending MSI-X state; the
  released vector is reused on reinit; DMA lease count returns to zero.
- Polled virtio-blk, framebuffer, PCI, paging, memory, timer, tasks, scheduler,
  interrupts, lease, and normal boot suites remain green.

Deliberately not verified:

- No real interrupt-mode timeout or automated reset/retry recovery: the poll
  path has its spin bound, but an interrupt wait that never gets a device MSI
  relies on the test timeout. Multi-inflight requests, multiple vectors,
  multiple queues, flush, indirect descriptors, and scatter-gather are still
  future work.
- The live MSI-X test is single-CPU QEMU with IF clear at the wait sites. The
  atomic wait helper's IF-set path is reasoned about but not driven by a
  preemptive task here; there is no scheduler-integrated blocking I/O wait or
  priority inheritance yet.
- No I/O APIC, legacy MSI (non-X), per-vector masking beyond MSI-X table/hook,
  IOMMU, SMP affinity, or real hardware validation. The ownership table is
  software authority, not a hardware capability.
- Interrupt latency under contention, hybrid poll/interrupt policy, and
  preemption-sensitive budgets are not measured; only single top-half and
  interrupt-to-deferred samples are recorded.

## Summary

1. `src/irq.nim` adds a fixed external-vector pool, epoch-tagged handles,
   explicit `masked -> active -> masked -> release` transitions with mask/unmask
   hooks, a shared dispatch trampoline that owns EOI, and audit counters.
2. `src/deferred.nim` adds a capacity-16 allocation-free FIFO with IRQ-safe
   enqueue from an ISR, overflow accounting, task-context drain, and task
   wakeup; `waitForInterruptUnless` closes the check-then-hlt lost-wakeup path.
3. `src/msix.nim` and `src/pci.nim` validate the PCI MSI-X capability, map its
   table at a per-BDF VA, program one xAPIC message entry with readback, and
   control per-vector mask and function enable/disable.
4. `src/virtioblk.nim` keeps poll mode as default and adds an explicit
   interrupt mode: claim one IRQ, program MSI-X vector 0 for queue 0, unmask
   only after `DRIVER_OK`, let the top half only read ISR status and enqueue a
   deferred completion, and quiesce pending IRRs before releasing the IRQ during
   teardown.
5. `src/irqtest.nim` plus `tools/boot/test-irq.sh` (`just test-irq`) prove the
   ownership/deferred model and the live interrupt path, while `just check`,
   `just test-hw`, and `just test-all` keep the existing contracts green.

## Things to try

- Submit two requests in interrupt mode and let both complete before draining
  deferred work. What must the top half store so one deferred callback does not
  consume the other's used entry, and where does the lease reference mask need
  another chain id?
- Change `deferredEnqueue` to drop the oldest item instead of rejecting the
  newest when full. Which latency or loss-of-isolation guarantee does that
  trade away, and what counters would you watch to notice it?
- Run the interrupt-mode test with timer preemption enabled and a second CPU-
  bound task. Measure how much `topTsc` and `irqToDeferTsc` change; is the
  top-half duration stable while wake-to-run latency grows?
- Move `virtioBlkMaskCompletionIrq` earlier in `virtioBlkShutdown` (after
  `msixDisable` instead of before). Construct the race where a completion
  arrives in that window and decide which invariant protects against losing
  the pending interrupt or freeing a live buffer.
- Add a second MSI-X vector for `msix_config` (device configuration changes)
  and see what ownership object state it needs when the driver resets the
  device before the vector is masked.
