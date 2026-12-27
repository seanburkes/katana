## Deterministic DMA lease authority model and allocator self-tests.
##
## The pure state-machine cases cover submit/complete, timeout with a late used
## entry, reset barriers, queue references, handoff, and illegal transitions.
## The allocator cases prove the lease table rejects stale epochs and refuses
## release/free until the reset retirement barrier is confirmed.

import ./serial
import ./memory
import ./dmaauthority

const
  KatanaLeaseTest {.intdefine.} = -1

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc leaseTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: LEASE FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc expectStep(state: DmaLeaseState, refs: uint64, event: DmaLeaseEvent,
                chain: uint16, wantState: DmaLeaseState, wantRefs: uint64,
                wantErr: DmaLeaseError, reason: string) =
  let got = dmaLeaseStep(state, refs, event, chain)
  if got.state != wantState or got.refs != wantRefs or got.err != wantErr:
    leaseTestFail(reason)

proc expectStatus(lease: DmaLease, wantState: DmaLeaseState,
                  wantRefs: uint64, reason: string) =
  var state = dlsFree
  var refs = 0'u64
  if dmaLeaseStatus(lease, state, refs) != dleOk:
    leaseTestFail(reason)
  if state != wantState or refs != wantRefs:
    leaseTestFail(reason)

proc runModelTests() =
  const Bit0 = 1'u64
  const Bit1 = 2'u64
  const QueueBit = 1'u64 shl int(DmaQueueRef)

  # Allocation, publish, completion, and release.
  expectStep(dlsFree, 0'u64, dleAlloc, 0'u16, dlsLeased, 0'u64,
    dleOk, "model alloc failed")
  expectStep(dlsLeased, 0'u64, dlePublish, 0'u16, dlsQueued, Bit0,
    dleOk, "model publish failed")
  expectStep(dlsQueued, Bit0, dleComplete, 0'u16, dlsLeased, 0'u64,
    dleOk, "model complete failed")
  expectStep(dlsLeased, 0'u64, dleRelease, 0'u16, dlsFree, 0'u64,
    dleOk, "model release failed")

  # Two live descriptor chains keep the lease queued until both complete.
  expectStep(dlsLeased, 0'u64, dlePublish, 0'u16, dlsQueued, Bit0,
    dleOk, "model first chain publish failed")
  expectStep(dlsQueued, Bit0, dlePublish, 1'u16, dlsQueued, Bit0 or Bit1,
    dleOk, "model second chain publish failed")
  expectStep(dlsQueued, Bit0 or Bit1, dleComplete, 0'u16, dlsQueued, Bit1,
    dleOk, "model first chain completion failed")
  expectStep(dlsQueued, Bit1, dleComplete, 1'u16, dlsLeased, 0'u64,
    dleOk, "model second chain completion failed")

  # Stop requested while queued: a late used entry clears the reference but
  # release still waits for the reset retirement barrier.
  expectStep(dlsQueued, Bit0, dleBeginRetire, 0'u16, dlsRetiring, Bit0,
    dleOk, "model begin-retire failed")
  expectStep(dlsRetiring, Bit0, dleRelease, 0'u16, dlsRetiring, Bit0,
    dleWrongState, "model released during reset")
  expectStep(dlsRetiring, Bit0, dleComplete, 0'u16, dlsRetiring, 0'u64,
    dleOk, "model late completion rejected")
  expectStep(dlsRetiring, 0'u64, dleRelease, 0'u16, dlsRetiring, 0'u64,
    dleWrongState, "model released after late completion before reset")
  expectStep(dlsRetiring, 0'u64, dleConfirmReset, 0'u16, dlsRetired, 0'u64,
    dleOk, "model reset confirmation failed")
  expectStep(dlsRetired, 0'u64, dleRelease, 0'u16, dlsFree, 0'u64,
    dleOk, "model release after reset failed")

  # Reset while a chain is still queued retires it without a used entry.
  expectStep(dlsQueued, Bit0, dleBeginRetire, 0'u16, dlsRetiring, Bit0,
    dleOk, "model queued begin-retire failed")
  expectStep(dlsRetiring, Bit0, dleConfirmReset, 0'u16, dlsRetired, 0'u64,
    dleOk, "model queued reset confirmation failed")
  expectStep(dlsRetired, 0'u64, dleRelease, 0'u16, dlsFree, 0'u64,
    dleOk, "model queued release after reset failed")

  # A reset barrier can also retire a directly queued frame.
  expectStep(dlsQueued, QueueBit, dleConfirmReset, 0'u16, dlsRetired,
    0'u64, dleOk, "model queue reset confirmation failed")

  # Queue ring ownership uses the reserved reference bit and blocks release.
  expectStep(dlsLeased, 0'u64, dlePublish, DmaQueueRef, dlsQueued,
    QueueBit, dleOk, "model queue publish failed")
  expectStep(dlsQueued, QueueBit, dleRelease, 0'u16, dlsQueued, QueueBit,
    dleWrongState, "model released with queue reference")
  expectStep(dlsQueued, QueueBit, dleComplete, DmaQueueRef, dlsLeased,
    0'u64, dleOk, "model queue completion failed")

  # Chain bounds, duplicate publications, and unqueued completions.
  expectStep(dlsLeased, 0'u64, dlePublish, 64'u16, dlsLeased, 0'u64,
    dleBadChain, "model accepted out-of-range chain")
  expectStep(dlsQueued, Bit0, dleComplete, 64'u16, dlsQueued, Bit0,
    dleBadChain, "model completed out-of-range chain")
  expectStep(dlsQueued, Bit0, dlePublish, 0'u16, dlsQueued, Bit0,
    dleChainAlreadyQueued, "model accepted duplicate chain publish")
  expectStep(dlsLeased, 0'u64, dleComplete, 0'u16, dlsLeased, 0'u64,
    dleWrongState, "model completed chain on leased frame")
  expectStep(dlsQueued, Bit0, dleComplete, 1'u16, dlsQueued, Bit0,
    dleChainNotQueued, "model completed unpublished chain")

  # Illegal transitions from free, leased, retiring, and retired states.
  expectStep(dlsFree, 0'u64, dlePublish, 0'u16, dlsFree, 0'u64,
    dleWrongState, "model published from free")
  expectStep(dlsFree, 0'u64, dleRelease, 0'u16, dlsFree, 0'u64,
    dleWrongState, "model released from free")
  expectStep(dlsLeased, 0'u64, dleAlloc, 0'u16, dlsLeased, 0'u64,
    dleWrongState, "model reallocated leased frame")
  expectStep(dlsRetiring, Bit0, dlePublish, 1'u16, dlsRetiring, Bit0,
    dleWrongState, "model published while retiring")
  expectStep(dlsRetired, 0'u64, dlePublish, 0'u16, dlsRetired, 0'u64,
    dleWrongState, "model published after reset")
  expectStep(dlsRetired, 0'u64, dleAlloc, 0'u16, dlsRetired, 0'u64,
    dleWrongState, "model allocated over retired lease")

proc runAllocatorTests() =
  let initialFree = freeFrameCount()

  var leaseA: DmaLease
  if not dmaLeaseAlloc(leaseA):
    leaseTestFail("allocator lease allocation failed")
  if leaseA.phys == 0'u64 or leaseA.epoch == 0'u64:
    leaseTestFail("allocator returned zero lease field")
  if not isDmaLeased(leaseA.phys):
    leaseTestFail("isDmaLeased missed an active lease")
  if freeFrame(leaseA.phys):
    leaseTestFail("freeFrame accepted a leased frame")
  expectStatus(leaseA, dlsLeased, 0'u64, "new lease not Leased")

  if dmaLeasePublish(leaseA, 0'u16) != dleOk:
    leaseTestFail("allocator publish failed")
  expectStatus(leaseA, dlsQueued, 1'u64, "publish did not queue lease")
  if freeFrame(leaseA.phys):
    leaseTestFail("freeFrame accepted a queued frame")
  if dmaLeaseRelease(leaseA):
    leaseTestFail("release accepted a queued lease")
  if dmaLeaseBeginRetire(leaseA) != dleOk:
    leaseTestFail("allocator begin-retire failed")
  if dmaLeaseRelease(leaseA):
    leaseTestFail("release accepted a retiring lease")
  if dmaLeaseComplete(leaseA, 0'u16) != dleOk:
    leaseTestFail("allocator late completion rejected")
  if dmaLeaseRelease(leaseA):
    leaseTestFail("late completion bypassed reset barrier")
  if dmaLeaseConfirmReset(leaseA) != dleOk:
    leaseTestFail("allocator reset confirmation failed")
  if not dmaLeaseRelease(leaseA):
    leaseTestFail("release failed after reset barrier")
  if dmaLeaseRelease(leaseA):
    leaseTestFail("double release accepted")
  if not freeFrame(leaseA.phys):
    leaseTestFail("released lease could not be freed")

  # Reuse the same physical frame and prove the old epoch is stale.
  var leaseB: DmaLease
  if not dmaLeaseAlloc(leaseB):
    leaseTestFail("allocator reuse allocation failed")
  if leaseB.phys != leaseA.phys:
    leaseTestFail("allocator did not reuse the freed frame")
  if leaseB.epoch == leaseA.epoch:
    leaseTestFail("reused lease kept the same epoch")
  if dmaLeasePublish(leaseA, 1'u16) != dleStaleEpoch:
    leaseTestFail("stale epoch publish was accepted")
  if dmaLeaseRelease(leaseA):
    leaseTestFail("stale epoch release was accepted")
  expectStatus(leaseB, dlsLeased, 0'u64, "stale operation mutated new lease")

  if dmaLeasePublish(leaseB, DmaQueueRef) != dleOk:
    leaseTestFail("queue reference publish failed")
  expectStatus(leaseB, dlsQueued, 1'u64 shl int(DmaQueueRef),
    "queue reference mask mismatch")
  if dmaLeaseRelease(leaseB):
    leaseTestFail("queue reference lease released early")
  if dmaLeaseConfirmReset(leaseB) != dleOk:
    leaseTestFail("queue reference reset confirmation failed")
  if not dmaLeaseRelease(leaseB) or not freeFrame(leaseB.phys):
    leaseTestFail("queue reference cleanup failed")

  if dmaLeasePublish(DmaLease(phys: 0'u64, epoch: 0'u64), 0'u16) !=
      dleInvalidLease:
    leaseTestFail("invalid lease token accepted")

  # Exhaustion leaves no partial lease and every slot is reusable.
  var held: array[MaxDmaLeases, DmaLease]
  for i in 0 ..< MaxDmaLeases:
    if not dmaLeaseAlloc(held[i]):
      leaseTestFail("lease table exhausted early")
  if dmaLeaseCount() != MaxDmaLeases:
    leaseTestFail("lease count mismatch at exhaustion")
  var extra: DmaLease
  if dmaLeaseAlloc(extra):
    leaseTestFail("lease table over-allocated")
  for i in 0 ..< MaxDmaLeases:
    if not dmaLeaseRelease(held[i]) or not freeFrame(held[i].phys):
      leaseTestFail("lease cleanup after exhaustion failed")
  if dmaLeaseCount() != 0:
    leaseTestFail("lease count did not return to zero")
  if freeFrameCount() != initialFree:
    leaseTestFail("free-frame count did not return to initial value")

proc runLeaseSelfTest() =
  runModelTests()
  runAllocatorTests()
  discard serial.writeString("KATANA: LEASE OK\n")
  katanaHalt()

proc leaseTestVariant*(): int =
  when KatanaLeaseTest >= 0:
    KatanaLeaseTest
  else:
    -1

proc runLeaseTest*(which: int) =
  if which != 0:
    leaseTestFail("bad lease test variant")
  runLeaseSelfTest()
