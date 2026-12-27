# 12 — A multi-inflight virtqueue, flush, and timeout recovery

## The question

Everything in the block driver so far assumed *one request at a time*. The
queue had room for eight descriptors, but the driver used descriptors 0, 1, and
2 over and over, kept a single pair of request/data frames, and waited until
that one request's used entry appeared before doing anything else. That was a
good way to learn the ring protocol, and a terrible way to use a device.

The question for this milestone is: what has to become real before more than
one request can be outstanding without corrupting DMA authority? Three things
change at once.

First, several descriptor chains must coexist in one descriptor table, and a
completion must be mapped back to the chain that owns it. Second, a pool of
buffers is no longer "the request buffer"; each chain needs its own leased
frames, and handles have to survive slot reuse without pointing at somebody
else's request. Third, and most important, a timeout is not "we stopped
waiting." If the device still holds a queued descriptor, the frames are still
in device authority until a reset is confirmed. This milestone makes that
distinction executable: timeout marks every in-flight chain retiring, resets
the device, waits for the reset barrier, retires the leases, releases the
frames, and reinitializes the device from scratch.

## What the queue looks like now

`src/vqmodel.nim` holds the pure arithmetic and the fixed in-flight table. The
queue is `VirtioBlkMaxQueueSize = 16` descriptors. Four chains of
`VqDescriptorsPerChain = 3` descriptors fit inside it:

```text
descriptor table (16 entries, 16 bytes each)
+----+----+----+  +----+----+----+  +----+----+----+  +----+----+----+
| 0  | 1  | 2  |  | 3  | 4  | 5  |  | 6  | 7  | 8  |  | 9  | 10 | 11 |
+----+----+----+  +----+----+----+  +----+----+----+  +----+----+----+
 \ req  data stat   \ req  data stat   \ req  data stat   \ req  data stat
   chain slot 0       chain slot 1       chain slot 2       chain slot 3
```

Each chain slot owns two DMA frames in addition to its three descriptors:

```text
frames[0]  descriptor ring
frames[1]  available ring
frames[2]  used ring
frames[3]  slot 0 request header (+ status byte at offset 16)
frames[4]  slot 0 data buffer (up to 4 KiB / 8 sectors)
frames[5]  slot 1 request header
frames[6]  slot 1 data buffer
...
frames[10] slot 3 data buffer
```

That is eleven leased frames at init: the three ring frames are published with
the reserved `DmaQueueRef` bit, so `dmaLeaseCountInState(dlsQueued) == 3`, and
the eight per-chain frames sit `dlsLeased`, waiting for a submit to publish a
chain reference.

A submit (`submitRequest` in `src/virtioblk.nim`) asks `vqAllocSlot()` for a
free slot. The table is a tiny state machine:

```text
free --alloc--> active --complete--> completed --release--> free
```

Each allocation receives a fresh generation, packed into a `VqHandle` with the
slot number. `vqHandleSlot()` rejects a handle whose generation does not match
the slot's current one, so a handle from before a slot was reused, or a handle
from before a timeout reinitialized the device, cannot complete or release the
new occupant. Releasing a completed slot returns it to the free state without
forgetting its generation, so the old handle stays stale.

Sector-range validation also lives in the pure model:
`vqSectorSpanValid(sector, count, capacity)` rejects zero counts, counts above
eight sectors, a start at or past capacity, and a span that would cross the
capacity boundary using a subtraction check:

```nim
if sector >= capacity: return false
uint64(count) <= capacity - sector
```

The 4 KiB data frame is the physical reason for the eight-sector limit. A
single-sector request is just the `count == 1` case; no separate code path is
needed, though the existing `virtioBlkReadSector` / `virtioBlkWriteSector`
helpers remain as one-call wrappers.

## Why the descriptor-next field bit us

The first version of the live test failed on the second in-flight chain with
`vbBadStatus` and status bytes of `0xFF` for slots 1 and 3. Slot 0 worked. The
status byte is written by the device through the third descriptor in a chain,
and we had written:

```nim
ramStoreU16(dataDesc + 14'u64, 2'u16)
```

That `2` is an *absolute descriptor-table index*, not an offset within the
chain. For slot 0, whose head is descriptor 0, `1` and `2` happen to be
`head + 1` and `head + 2`, so the bug was invisible. For slot 1, whose head is
descriptor 3, the chain jumped back to descriptors 1 and 2 — slot 0's data and
status descriptors. The device wrote slot 0's status and slot 1's status never
arrived.

The fix is to compute next links from the chain head:

```nim
let head = int(vqChainHead(slot))
...
ramStoreU16(descBase + 14'u64, uint16(head + 1))       # request -> data
...
ramStoreU16(dataDesc + 14'u64, uint16(head + 2))       # data -> status
```

A flush request has only two descriptors (header and status), so its request
descriptor points directly at `head + 1` and its status descriptor ends the
chain with `next = 0`. The lesson is worth keeping: single-chain tests do not
find ring-index arithmetic bugs when every index starts at zero.

## Completion in used-ring order

The device consumes an available-ring entry by its head descriptor index and
returns that same index as the used entry's `id`. `observeAvailableCompletions`
in `src/virtioblk.nim` walks used entries in `used.idx` order:

```text
lastUsedIdx --slot mask--> used.ring[e]
                               |
                               v
                   usedId = head descriptor index
                               |
                   vqChainSlotFromUsedId() --> chain slot
                               |
                   active slot? --yes--> complete lease refs
                               |            validate status/length
                               v            complete slot + record path
                         no: invalidUsedCount++
```

`vqChainSlotFromUsedId` validates that the used id is 16-bit, divisible by
three, maps to a slot below four, and that the whole three-descriptor chain is
inside the requested queue size. Anything else increments
`invalidUsedCount` instead of blindly treating an arbitrary used id as a slot.

For each valid completion the driver first calls `dmaLeaseComplete` for the
request and data frames (using the slot number as the chain reference), then
checks the used length and the device status byte. Expected used length is
`1 + sectors * 512` for a read (the data plus the status byte), `1` for a write,
and `1` for a flush. The completion timestamp and notification path are
recorded against the chain's own submit timestamp, not a global "last submit",
and the handle moves to `completed` so the caller can copy read data or reap
it with `virtioBlkReleaseHandle`.

The interrupt top half now has only a small change: it asks whether *any*
chain slot is active (`vqActiveCount > 0`) before enqueuing the deferred
completion item. The deferred callback drains every ready used entry, so one
interrupt can retire several chains. Poll and hybrid waits use the same
`virtioBlkWaitHandle` loop: poll observes used entries directly in the poll
window, while interrupt/hybrid fallback drains deferred work and waits on the
owned vector.

## Flush and multi-sector requests

The device feature negotiation now requires two bits: `VIRTIO_F_VERSION_1` in
the high feature word (bit 32 overall) and `VIRTIO_BLK_F_FLUSH` (low word bit
9). The guest feature low word requests flush; the high word keeps version 1.
If the device does not offer flush, init fails closed with
`vbFeatureUnsupported` rather than sending a request type the device might not
implement.

A flush uses `VIRTIO_BLK_T_FLUSH = 4` with no data descriptor:

```text
request header (16 bytes: type=4, reserved=0, sector=0)
descriptor 0: request frame, len 16, device-readable
descriptor 1: status byte at request+16, len 1, device-writable
```

The completion must report used length 1 and status 0. A multi-sector read or
write uses the same two descriptors plus a data descriptor whose length is
`sectorCount * 512`; the data lives inside the slot's single 4 KiB frame, so
eight sectors fit exactly.

## Timeout is a reset, not a stop

`virtioBlkWaitHandle` enforces a bounded wait. Poll mode counts spins up to
`d.pollSpinLimit` (default `PollSpins = 50_000_000`); interrupt/hybrid fallback
counts wait iterations up to `MaxInterruptWaits`. On exhaustion it calls
`timeoutAndRecover`, which goes through `recoverDevice`.

The recovery sequence is deliberately ordered around the DMA authority rules
from milestone 09:

1. Every active chain slot is marked completed with `vbTimeout`, and its
   request and data frames (data absent for flush) get `dmaLeaseBeginRetire`.
   Their leases move `Queued -> Retiring`; release is now refused. New
   submissions are refused because `d.ready` is still true only until teardown
   begins.
2. `teardownDevice(..., markFailed = true)` masks the owned IRQ, disables
   MSI-X, writes `VirtioStatusFailed` (128) and then status `0` to reset the
   device, and spins until the device reports status 0.
3. Only after that confirmed reset does `resetAndRetire` call
   `dmaLeaseConfirmReset` on every leased frame. That clears all chain and
   queue references and moves every lease to `Retired`. Then `releaseFrames`
   releases the lease and frees the physical frame. A failed reset returns
   `vbResetFailed` without pretending the frames are reclaimable.
4. The deferred queue is drained, the pending vector is quiesced, the IRQ
   object and MSI-X table are closed, and the transport is closed.
5. `virtioBlkInit` runs again on the saved `pciDev` with the same mode and
   hybrid budget, allocating fresh frames with fresh lease epochs. Completion
   stats and recovery counters are preserved across the reinit; the fresh
   queue's in-flight table starts empty, so every old handle is stale.

`virtioBlkShutdown` uses the same teardown with `markFailed = false`, and
`virtioBlkRecover` exposes the explicit recovery path. Both are idempotent:
after the first shutdown the transport is closed, the IRQ/MSI-X state is
cleared, and the frame array is zeroed, so a second shutdown finds nothing to
release and returns cleanly.

Because a live stalled device is awkward to construct reliably with QEMU, the
test build has two small hooks in `src/virtioblk.nim`:
`virtioBlkStallNextForTest` publishes the next request's descriptors, lease
references, and available-ring index but skips the notify write, and
`virtioBlkSetPollLimitForTest` shortens the poll budget to 256 spins. That
produces a real live timeout: the descriptor is genuinely published with
queued lease refs, the device never sees it, the poll loop exhausts, and the
recovery path resets, retires, frees, and reinitializes. Before the wait, the
test checks that three ring leases plus two chain leases are queued; after
recovery it checks that the counts are back to `3 queued + 8 leased` with
nothing retiring and no leaked lease or frame.

## Running it

```sh
just check
just test-queue
just test-all
```

`just test-queue` builds two variants. Variant 0 runs the pure model checks:

```text
QUEUE: model ok
KATANA: QUEUE OK
```

Variant 1 runs the live path over a disposable 1 MiB raw disk. The observed
serial output was:

```text
KATANA: BOOT OK
QUEUE: model ok
QUEUE: live qsize=16 maxInflight=4 timeout=1 recover=1
KATANA: QUEUE OK
```

The test script requires exactly one `KATANA: BOOT OK`, one `KATANA: QUEUE OK`,
the model line, and the live regex
`QUEUE: live qsize=16 maxInflight=4 timeout=1 recover=1`. It also checks the
disk after QEMU terminates: sectors 16–23 contain the multi-sector write
pattern, sector 40 begins with `KATANA-FLUSH-12`, sector 41 begins with
`KATANA-NOFLUSH-12`, and sectors 0 and 7 still contain their original `0xA5`
and `0x5A` fills.

The live test covers, in order:

- An 8-sector write/read round-trip through one chain and bounds rejection for
  zero-sector, nine-sector, crossing-capacity, out-of-range, and nil-buffer
  requests.
- Four requests submitted before any is waited, with a fifth rejected as
  `vbBusy`; the queue holds `3 + 2 * 4 = 11` queued leases while all four
  chains are in flight; used ids are checked against the trace and data is
  copied back per handle before release.
- Twenty sequential one-sector reads so `avail.idx` and `used.idx` advance past
  the 16-entry queue and the ring slots wrap.
- Flush followed by an unflushed write, both read back in the guest and
  observed on the host disk after QEMU exits.
- A stalled request that times out, returns `vbTimeout`, bumps recover counts,
  records a timeout in the preserved notification snapshot, rejects the stale
  handle, and is followed by a successful read on the reinitialized device.
- Explicit recovery on an idle device, then two consecutive `virtioBlkShutdown`
  calls with zero leaked leases.
- An interrupt-mode device with two in-flight chains completed through the
  shared deferred path, then double shut down.

The complete `just test-all` run afterwards passed every existing suite
(exceptions, hw, interrupts, irqsafety, irq, leases, memory, notify, paging,
queue, sched, tasks, time).

## What this milestone verified and what it did not

Verified under QEMU/OVMF:

- Pure model rules for slot allocation, completion, release, generation reuse
  and wrap, ring slot masking/wrap, used-id alignment and bounds, and sector
  span checks.
- Live multi-sector, multi-inflight, wraparound, flush, timeout recovery,
  explicit recovery, double shutdown, and interrupt multi-inflight paths over
  the disposable disk.
- DMA authority throughout: all eleven leases present at init, two more chain
  leases queued for every active request, and no leases or frames left behind
  after normal shutdown, timeout recovery, or repeated shutdown.

Deliberately not verified or implemented:

- Indirect descriptors, scatter-gather beyond the fixed three-descriptor
  chains, multiqueue, or hot-unplug. The queue is still single-queue.
- Host write-cache durability. Both the flushed and unflushed signatures were
  present on the host disk after QEMU terminated; with a file-backed raw image
  and QEMU's default caching, that does not distinguish flush durability from
  host writeback. The guest proves only that the flush request completed with
  status OK and used length 1.
- A live device-reported I/O error or a device that refuses reset. The error
  mapping exists in the status-byte switch and the reset failure returns
  `vbResetFailed`, but those paths are not forced in QEMU.
- Real hardware, SMP, or performance under load. `maxInflightSeen` is a
  correctness/diagnostic counter, not a throughput benchmark.

## Summary

1. `src/vqmodel.nim` defines the pure queue/slot model: 16-descriptor layout,
   four generation-tagged chain slots, used-id-to-slot validation, and sector
   span bounds.
2. `src/virtioblk.nim` adds per-chain request/data frames, chained descriptors
   with absolute next indices, multi-inflight submit/wait/copy/release APIs,
   notification-aware completion in used-ring order, multi-sector I/O, flush
   feature negotiation, and reset-based timeout recovery.
3. `src/queuetest.nim` and `tools/boot/test-queue.sh` (`just test-queue`) prove
   the model deterministically and exercise the live queue, flush, wrap,
   timeout recovery, and interrupt paths with host-side disk verification.
4. Existing hw/irq/notify tests were updated only for the new lease-count
   baseline (`3 queued + 8 leased` at init) and remain green.

## Things to try

- Submit four chains with known distinct sectors, then inspect
  `blk.usedIdTrace` immediately after the first `virtioBlkWaitHandle` call.
  Does QEMU ever return an out-of-order completion for this queue? What would
  break if `observeAvailableCompletions` stopped after one entry?
- Change the timeout path to reset only one chain's frames instead of all
  active chains. Which lease states can no longer be released, and why does
  the device reset barrier have to retire the whole queue?
- Set `virtioBlkMaxRequestSectors` to 9 in a scratch copy and see which bounds
  check rejects the request first. Why is the capacity subtraction check safer
  than adding `sectorCount` to `sector`?
- Make the flush test write a signature, reset QEMU without a clean exit, and
  compare that with `KATANA-NOFLUSH-12`. What would you need to observe to
  claim durability rather than completion status?
