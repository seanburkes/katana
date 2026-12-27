# 09 — DMA lease epochs and queued-descriptor authority

## The question

In milestone 08, Katana handed five physical frames to a virtio-blk device and
marked them *leased*. That flag answered one question — "did the kernel hand
this frame to a device?" — and `freeFrame()` refused to reuse a leased frame.
It did not answer the question that actually matters for reclamation:

> Once the driver decides a request is over, **how do we know the device can
> no longer touch that frame?**

For the single polled request in milestone 08, the answer was easy: wait until
`used.idx` advances, then reset the device before releasing the frames. That
argument works only because there is exactly one request in flight and the
driver never returns early. The moment a second descriptor is queued, a
request times out, or a reset is initiated while the device is still running,
"we observed one completion" and "we wrote zero to the status register" are
just statements of intent, not proofs of quiescence. Recent work calls this
gap **false finality**: the driver believes a buffer is finished while that
authority has not actually been retired.

This milestone makes DMA frame authority explicit. Every lease gets a fresh
epoch, every frame carries a small authority state plus a bitmask of which
descriptor chains or queue attachments may still reference it, and release is
refused until the references complete *and* a device-reset retirement barrier
has been confirmed.

## Why a leased bit is not enough

Picture the timeout path. The driver posts descriptor chain 0 referencing the
request frame and the data frame, rings the notify doorbell, and spins on
`used.idx`. The spin budget expires. What may the driver do now?

```
timeout returns
       |
       +--> can we free the data frame?          NO: device may still DMA into it
       |
       +--> "stop requested" was written?        not a barrier; device may be mid-DMA
       |
       +--> a used entry arrives later?          that chain retired, but a reset
                                                  still has not confirmed quiescence
```

If the driver frees the data frame immediately, the allocator can hand the same
physical page to another subsystem while the device still holds its physical
address in a descriptor. That is not a memory leak; it is a use-after-free by a
bus master.

The milestone separates three questions that the old bit collapsed:

1. **Is this frame leased at all?** A monotonic epoch distinguishes the current
   lease from an old token for the same physical frame.
2. **Which authority holders may still touch it?** A 64-bit mask records live
   descriptor-chain and queue references.
3. **Has the device stopped?** Only a confirmed reset barrier moves a frame to
   a state where release is legal.

## The authority state machine

`src/dmaauthority.nim` holds the pure part: no addresses, no memory writes, just
`dmaLeaseStep(state, refs, event, chain)` returning `(state, refs, err)`. The
states are:

```
                  publish chain
        +------+ --------------> +--------+ complete last ref +------+
        |Leased|                 | Queued | ----------------> |Leased|
        +------+ <-------------- +--------+                   +------+
           |       complete all refs   |                          |
           |                           | begin retire             |
           | begin retire              v                          |
           |                        +----------+                 |
           +----------------------> | Retiring | <---------------+ (from Leased)
                                    +----------+
                                         |
                                  confirm reset barrier
                                         |
                                         v
                                    +---------+
                                    | Retired |
                                    +---------+
                                         | release
                                         v
                                      +------+
                                      | Free |
                                      +------+
```

- **Free** — no lease occupies the slot.
- **Leased** — `dmaLeaseAlloc()` owns a zeroed frame; the CPU may write it, but
  no descriptor chain has been published yet.
- **Queued** — at least one descriptor chain or queue attachment may reference
  the frame. The device may read or DMA into it.
- **Retiring** — a stop or reset was requested. New publications are refused.
  A late completion may still clear its reference bit, but the frame stays
  `Retiring` and release stays refused.
- **Retired** — the driver read back status `0` from the device reset and
  confirmed the retirement barrier. Outstanding references are cleared and
  release is allowed.

`dmaLeaseStep()` at `src/dmaauthority.nim:50` encodes every transition,
including error cases: publishing from `Retiring` is `dleWrongState`,
completing a chain that was never published is `dleChainNotQueued`, publishing
the same chain twice is `dleChainAlreadyQueued`, and a chain id outside
`0..63` is `dleBadChain`. The reserved bit `DmaQueueRef = 63` represents a
queue's ongoing ownership of its ring frames, so the three ring frames stay
`Queued` for the lifetime of an enabled queue rather than only during a single
request.

Why a bitmask instead of a counter? For the current one-request driver a count
would suffice, but the mask names *which* chains still hold authority. That is
the bookkeeping the next milestone — multiple in-flight descriptors — will
need, and model tests can assert exact reference sets instead of opaque
counts.

## Epochs make stale tokens harmless

The lease table in `src/memory.nim` stores one slot per DMA frame:

```
DmaLeaseSlot:
  phys   uint64     physical base address of the frame
  epoch  uint64     monotonic generation assigned at dmaLeaseAlloc()
  state  DmaLeaseState
  refs   uint64     64 reference bits (descriptor chains + queue ref)
```

Callers never pass just a physical address anymore; they hold a value token:

```nim
DmaLease = object
  phys*: uint64
  epoch*: uint64
```

`dmaLeaseAlloc()` at `src/memory.nim:459` allocates a zeroed frame, takes the
next nonzero epoch from `nextDmaEpoch()`, and stores both in the slot. Every
operation calls `checkDmaLease()` at `src/memory.nim:435`, which finds the slot
by physical address and compares `lease.epoch` with the slot's epoch. If the
frame was released and reallocated, the old token's epoch no longer matches and
the operation fails with `dleStaleEpoch` before any state changes.

That is why `dmaLeasePublish()`, `dmaLeaseComplete()`, `dmaLeaseBeginRetire()`,
`dmaLeaseConfirmReset()`, and `dmaLeaseRelease()` (`src/memory.nim:481`–`514`)
all take a `DmaLease` token. A delayed completion or teardown event captured
from an earlier lease cannot accidentally retire a new lease on the same
physical page.

`freeFrame()` at `src/memory.nim:411` still refuses any frame that appears in
the lease table, no matter which state it is in. The new restriction is on
`dmaLeaseRelease()`: it runs the pure `dleRelease` transition and therefore
returns `false` while the frame is `Queued` or `Retiring`. You cannot release a
frame while the device may still touch it, and once released you still cannot
free it twice.

## Wiring virtio-blk to authority, not optimism

`src/virtioblk.nim` now stores `DmaLease` tokens instead of raw physical
addresses and publishes/retires references at the exact points where hardware
authority changes:

```
queue enable readback == 1
   |
   +--> publish DmaQueueRef on desc, avail, used ring frames   (line 221)

submitRequest():
   fill req + data descriptors
   |
   +--> publish chain 0 on req and data frames                 (lines 302,304)
   |
   +--> store-release avail.idx, notify device
   |
   +--> poll used.idx
          |
          +-- timeout: beginRetire(req, data), ready=false   (lines 320,321)
          |           refs stay queued/retiring -> release refused
          |
          +-- used observed: complete chain 0 on req and data (lines 331,333)
                      -> returns to Leased when no other refs remain

teardown / init failure:
   write status 0, poll until readback == 0
   |
   +--> confirm reset barrier on every frame                    (resetAndRetire)
   |
   +--> dmaLeaseRelease() then freeFrame()                      (releaseFrames)
```

The order matters in both directions. On submit, the driver publishes the
request/data references *before* the availability index store-release and the
notify MMIO write that expose the chain to the device. On completion, it
completes the chain references *before* validating `used.id`, `usedLen`, or the
request status byte, because observing the used entry already means the device
has finished with that descriptor chain — even if the device returned an I/O
error.

The reset path (`resetAndRetire()` at `src/virtioblk.nim:104`) is deliberate
about the barrier. It does not call `dmaLeaseConfirmReset()` immediately after
writing status `0`; it polls `device_status` until a read returns `0`, and only
then confirms retirement on every frame. `releaseFrames()` at
`src/virtioblk.nim:96` only frees a frame whose `dmaLeaseRelease()` succeeded,
so a failed reset leaves the lease visibly leaked rather than silently freeing
memory the device may still access.

If a request times out, `submitRequest()` calls `dmaLeaseBeginRetire()` on the
request and data frames and sets `d.ready = false`. The driver does not
automatically reset and retry in this milestone; a caller must call
`virtioBlkShutdown()` (or otherwise reset the device) before those frames can
be released. Model and allocator tests cover the late-used-entry case directly.

## Testing the state machine and the table

`src/leasetest.nim` has two layers:

- **Pure model tests (`runModelTests`, line 39).** These call
  `dmaLeaseStep()` on fixed states and reference masks, asserting exact
  resulting states, masks, and errors. Cases include: basic
  allocate/publish/complete/release; two chains keeping a frame queued until
  both complete; stop-requested followed by a late completion staying
  `Retiring` until reset confirmation; reset while still queued; queue
  reference bit 63 blocking release; out-of-range, duplicate, and unqueued
  chain errors; and illegal transitions from `Free`, `Leased`, `Retiring`, and
  `Retired`.
- **Allocator tests (`runAllocatorTests`, line 125).** These exercise the real
  static table and frame allocator: `freeFrame()` refused for leased/queued
  frames, release refused while queued or retiring, late completion not
  bypassing the reset barrier, release following `dmaLeaseConfirmReset()`,
  deterministic reuse of the same physical frame with a different epoch and
  `dleStaleEpoch` for the old token, invalid zero tokens, and table exhaustion
  returning cleanly to the original free-frame count.

`src/hwtest.nim` still runs the virtio-blk hardware test, but now checks the
live authority state too: after `virtioBlkInit()` there must be five active
leases with the three ring frames `Queued` and the request/data frames
`Leased`; after each read and write that distribution must return to the same
shape; and after `virtioBlkShutdown()` there must be zero leases in any
non-free state. The existing partial-init exhaustion test was updated to use
epoch tokens and still proves a failed init leaks neither leases nor frames.

## Running the milestone

```sh
$ just test-leases
leases: KATANA: LEASE OK (once) from build/serial-leases.bin
```

The serial capture from that boot is just the two expected markers:

```text
KATANA: BOOT OK
KATANA: LEASE OK
```

The hardware suite re-runs all three device variants:

```sh
$ just test-hw
  ok    framebuffer: KATANA: FB OK (once) from build/serial-hw-0.bin
  ok    pci: KATANA: PCI OK (once) from build/serial-hw-1.bin
  ok    virtio-blk: KATANA: VIRTIO OK (once) from build/serial-hw-2.bin
hw: all devices passed
```

The virtio-blk boot serial output is unchanged from the previous milestone,
which is the point — the new authority checks are assertions, not new normal
boot behavior:

```text
KATANA: BOOT OK
HW: virtio candidate 0:3.0 vendor=0x1af4 device=0x1001 class=0x01/0x00
HW: virtio candidate capacity=131072
HW: virtio candidate 0:4.0 vendor=0x1af4 device=0x1001 class=0x01/0x00
HW: virtio candidate capacity=2048
HW: virtio capacity=2048 qsize=8
HW: virtio usedLen=513
KATANA: VIRTIO OK
```

`just check` stays green with the same ELF contract and boot smoke:

```text
Summary
  all checks passed in 177 ms
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 2075 ms
check: build 2464 ms, elf 182 ms, boot 2084 ms, total 4730 ms
```

Useful symbols from `nm build/kernel.elf` in the observed build:

```text
ffffffff80006ba0 t dmaLeaseStep__dmaauthority_u39
ffffffff8000c740 t dmaLeaseAlloc__memory_u480
ffffffff8000c830 t dmaLeasePublish__memory_u517
ffffffff8000caf0 t dmaLeaseComplete__memory_u521
ffffffff8000ca10 t dmaLeaseBeginRetire__memory_u525
ffffffff8000cbd0 t dmaLeaseConfirmReset__memory_u528
ffffffff8000c910 t dmaLeaseRelease__memory_u531
ffffffff8000cd00 t dmaLeaseStatus__memory_u550
ffffffff80068820 b dmaLeaseSlots__memory_u85
ffffffff800158d0 t resetAndRetire__virtioblk_u96
ffffffff800164d0 t virtioBlkShutdown__virtioblk_u321
```

## What this milestone verified and what it did not

Verified under QEMU/OVMF:

- The pure state machine rejects all tested illegal transitions and requires a
  reset barrier before releasing a retiring frame, even after a late
  completion.
- The allocator refuses to free every leased state, refuses release while
  queued or retiring, detects stale epochs after frame reuse, and returns the
  lease table and free-frame count to their starting values after exhaustion.
- virtio-blk publishes ring ownership at queue enable, publishes/completes
  chain 0 around each request, and confirms reset before releasing all five
  frames on shutdown.
- The existing framebuffer, PCIe, virtio-blk disk, paging, paging-exception,
  memory, timer, interrupt-safety, task, scheduler, and normal-boot suites
  remain green under `just test-all`.
- The ELF contract is unchanged: no new undefined symbols, no TLS, no FP/SIMD
  instructions, and exactly the previously pinned Limine request blocks.

Deliberately not verified:

- No real timeout was injected into the virtio-blk hardware path; timeout and
  late-used-entry sequences are exercised by the model and allocator tests.
  A live timeout needs a fault-injection hook or a stalled ring.
- All QEMU runs are single-CPU and polled; no device interrupts, MSI-X, SMP,
  or concurrent submitters exist.
- There is no IOMMU, so DMA uses raw physical addresses; the lease table is
  software authority, not hardware isolation.
- No permission or direction tag distinguishes device-read from device-write
  frames, and no capability token mediates handoff between subsystems.
- Multiple in-flight requests, descriptor chains other than the existing
  three-descriptor request, flush, automated reset/retry, and deferred
  reclamation are future work.

## Summary

1. `src/dmaauthority.nim` defines a pure per-frame authority state machine
   (`Free`, `Leased`, `Queued`, `Retiring`, `Retired`) with a 64-bit
   descriptor-chain/queue reference mask and reserved queue bit 63.
2. `src/memory.nim` issues monotonic epochs in `(phys, epoch)` lease tokens,
   keeps the static 64-slot table, refuses release while queued or retiring,
   and keeps `freeFrame()` refusing every leased state.
3. `src/virtioblk.nim` publishes queue and chain references before exposing
   work to the device, completes chains only after used entries are observed,
   and confirms the reset barrier only after status `0` is read back.
4. `src/leasetest.nim` plus `tools/boot/test-leases.sh` (`just test-leases`)
   prove the model transitions and allocator rules; `just test-hw` and
   `just test-all` prove the driver and the rest of the kernel stayed green.

## Things to try

- Change the model test for a timeout so a *second* chain is still live when a
  late completion arrives for the first. What should the reference mask look
  like, and when does release become legal?
- Queue two requests using chain ids 0 and 1 in `virtio-blk`. Which additional
  state must the driver keep to map a used-ring entry back to its token, and
  why is `used.id` not enough on its own?
- Move the reset confirmation earlier — right after writing status `0` instead
  of after reading it back. Construct a model sequence where that releases a
  frame the device can still access and explain what real hardware could do in
  that window.
- Allocate a lease, release it, allocate again, and deliberately call
  `dmaLeaseComplete()` with the old token but the new physical address. Follow
  `checkDmaLease()` to see exactly where the stale epoch is caught.
- Call `dmaLeaseConfirmReset()` twice and observe that it is already a no-op
  from `Retired`. Then decide whether `dleBeginRetire` from `Retiring` should
  likewise be idempotent, and add a model assertion either way.
