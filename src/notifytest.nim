## Deterministic notification-policy model tests and live virtio-blk tests.
##
## Variant 0 exercises the pure poll/interrupt/hybrid state machine, saturating
## counters, latency histograms, and snapshot invariants. Variant 1 runs live
## virtio-blk reads/writes in poll, interrupt, hybrid-poll, and
## hybrid-interrupt-fallback modes against a disposable 1 MiB test disk.

import ./exceptions
import ./apic
import ./pci
import ./memory
import ./virtioblk
import ./notifymodel
import ./serial

const
  KatanaNotifyTest {.intdefine.} = -1
  ExpectedTestDiskSectors = 2048'u64
  VirtioSectorSize = 512
  HybridPollTestBudget = 50_000_000'u32

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc notifyTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: NOTIFY FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

template require(cond: untyped, reason: string) =
  if not cond:
    notifyTestFail(reason)

proc writeDec(value: uint64) =
  var digits: array[20, uint8]
  var count = 0
  var x = value
  if x == 0'u64:
    discard serial.writeByte(uint8(ord('0')))
    return
  while x > 0'u64:
    digits[count] = uint8(ord('0') + int(x mod 10'u64))
    inc count
    x = x div 10'u64
  while count > 0:
    dec count
    discard serial.writeByte(digits[count])

proc testPolicyModel() =
  var hybrid = notifyBeginRequest(nmHybrid, 3'u32)
  require(hybrid.phase == nphPollWindow and hybrid.spinsUsed == 0'u32,
    "hybrid did not start in the poll window")
  require(notifyStep(hybrid, false) == ndPoll and
    hybrid.spinsUsed == 1'u32, "hybrid poll spin 1 failed")
  require(notifyStep(hybrid, false) == ndPoll and
    hybrid.spinsUsed == 2'u32, "hybrid poll spin 2 failed")
  require(notifyStep(hybrid, false) == ndPoll and
    hybrid.spinsUsed == 3'u32, "hybrid poll spin 3 failed")
  require(notifyStep(hybrid, false) == ndWaitInterrupt and
    hybrid.phase == nphInterruptWait and hybrid.path == npNone,
    "hybrid budget expiry did not enter interrupt wait")
  require(notifyStep(hybrid, false) == ndWaitInterrupt,
    "interrupt wait did not remain waiting")
  require(notifyStep(hybrid, true) == ndComplete and
    hybrid.path == npInterrupt and hybrid.phase == nphComplete,
    "interrupt completion did not record the interrupt path")
  require(notifyStep(hybrid, false) == ndComplete,
    "completed state was not sticky")

  var early = notifyBeginRequest(nmHybrid, 4'u32)
  require(notifyStep(early, false) == ndPoll, "early hybrid check failed")
  require(notifyStep(early, false) == ndPoll, "early hybrid second check failed")
  require(notifyStep(early, true) == ndComplete and early.path == npPoll,
    "early hybrid completion did not stay on poll path")

  var noBudget = notifyBeginRequest(nmHybrid, 0'u32)
  require(noBudget.phase == nphInterruptWait,
    "zero-budget hybrid did not start in interrupt wait")
  require(notifyStep(noBudget, false) == ndWaitInterrupt,
    "zero-budget hybrid did not wait")
  require(notifyStep(noBudget, true) == ndComplete and
    noBudget.path == npInterrupt,
    "zero-budget hybrid completion path mismatch")

  var poll = notifyBeginRequest(nmPoll)
  require(poll.phase == nphPollWindow, "poll mode did not start polling")
  for i in 0 ..< 64:
    require(notifyStep(poll, false) == ndPoll,
      "poll mode left polling before completion")
  require(poll.spinsUsed == 64'u32, "poll spin count mismatch")
  require(notifyStep(poll, true) == ndComplete and poll.path == npPoll,
    "poll completion path mismatch")
  var saturated = notifyBeginRequest(nmPoll)
  saturated.spinsUsed = 0xFFFFFFFF'u32
  require(notifyStep(saturated, false) == ndPoll and
    saturated.spinsUsed == 0xFFFFFFFF'u32,
    "poll spin counter did not saturate")

  var interrupt = notifyBeginRequest(nmInterrupt)
  require(interrupt.phase == nphInterruptWait,
    "interrupt mode did not start waiting")
  require(notifyStep(interrupt, false) == ndWaitInterrupt,
    "interrupt mode left the wait phase")
  require(notifyStep(interrupt, true) == ndComplete and
    interrupt.path == npInterrupt,
    "interrupt completion path mismatch")

proc testCounterModel() =
  require(notifyElapsed(100'u64, 250'u64) == 150'u64,
    "elapsed time mismatch")
  require(notifyElapsed(250'u64, 100'u64) == 0'u64,
    "reversed timestamps underflowed")
  require(notifySatAdd(5'u64, 7'u64) == 12'u64,
    "saturating add mismatch")
  require(notifySatAdd(0xFFFFFFFFFFFFFFFE'u64, 10'u64) ==
    0xFFFFFFFFFFFFFFFF'u64, "saturating add overflowed")

  require(notifyLatencyBucket(0'u64) == 0,
    "zero latency bucket mismatch")
  require(notifyLatencyBucket(1_000'u64) == 0,
    "first latency boundary mismatch")
  require(notifyLatencyBucket(1_001'u64) == 1,
    "second latency bucket mismatch")
  require(notifyLatencyBucket(NotifyLatencyMaxTsc) ==
    NotifyHistogramBuckets - 1, "max latency bucket mismatch")
  require(notifyLatencyBucket(NotifyLatencyMaxTsc + 1'u64) == -1,
    "out-of-range latency was bucketed")

  var stats = NotifyStats()
  notifyRecordRequest(stats, 100'u64)
  require(stats.requestCount == 1'u64 and stats.lastSubmitTsc == 100'u64 and
    stats.lastPollSpins == 0'u32, "request recording mismatch")
  notifyRecordPollSpins(stats, 17'u32)
  require(stats.lastPollSpins == 17'u32 and stats.pollSpinsTotal == 17'u64,
    "poll spin recording mismatch")
  require(notifyRecordLatency(stats, 500'u64) == 0 and
    stats.latencyHistogram[0] == 1'u64, "histogram record mismatch")
  let beforeSkip = stats.histogramSkipped
  require(notifyRecordLatency(stats, NotifyLatencyMaxTsc + 1'u64) == -1 and
    stats.histogramSkipped == beforeSkip + 1'u64,
    "histogram did not skip an out-of-range sample")
  require(stats.latencyHistogram[NotifyHistogramBuckets - 1] == 0'u64,
    "out-of-range sample entered the last bucket")

  notifyRecordCompletion(stats, npPoll, false, 100'u64, 2_500'u64, 1'u16)
  require(stats.completedCount == 1'u64 and stats.errorCount == 0'u64 and
    stats.pollPathCount == 1'u64 and stats.interruptPathCount == 0'u64,
    "poll completion counters mismatch")
  require(stats.lastFirstCompletionTsc == 2_500'u64 and
    stats.lastRequestLatencyTsc == 2_400'u64 and
    stats.maxRequestLatencyTsc == 2_400'u64 and
    stats.lastUsedIndex == 1'u16 and stats.maxUsedIndex == 1'u16,
    "poll completion timestamps mismatch")
  require(notifySnapshotElapsedValid(stats),
    "valid snapshot failed the elapsed invariant")

  notifyRecordRequest(stats, 3_000'u64)
  notifyRecordCompletion(stats, npInterrupt, true, 3_000'u64, 2_000'u64,
    2'u16)
  require(stats.errorCount == 1'u64 and stats.interruptPathCount == 1'u64 and
    stats.lastRequestLatencyTsc == 0'u64 and
    stats.lastFirstCompletionTsc == 3_000'u64,
    "reversed completion timestamp was not clamped")
  require(stats.maxRequestLatencyTsc == 2_400'u64,
    "reversed completion changed the max latency")
  require(notifySnapshotElapsedValid(stats),
    "clamped snapshot failed the elapsed invariant")

  notifyRecordTopHalf(stats, 120'u64)
  require(stats.lastTopHalfTsc == 120'u64 and
    stats.maxTopHalfTsc == 120'u64, "top-half timing mismatch")
  notifyRecordInterruptToCompletion(stats, 900'u64)
  notifyRecordWakeToCompletion(stats, 50'u64)
  require(stats.lastIrqToCompletionTsc == 900'u64 and
    stats.lastWakeToCompletionTsc == 50'u64 and
    notifySnapshotElapsedValid(stats), "deferred timing mismatch")
  notifyRecordTimeout(stats)
  require(stats.timeoutCount == 1'u64, "timeout counter mismatch")

  var maxed = NotifyStats()
  maxed.requestCount = 0xFFFFFFFFFFFFFFFF'u64
  notifyRecordRequest(maxed, 1'u64)
  require(maxed.requestCount == 0xFFFFFFFFFFFFFFFF'u64,
    "request counter did not saturate")

proc testModel() =
  testPolicyModel()
  testCounterModel()
  discard serial.writeString("NOTIFY: model ok\n")

proc isVirtioBlockDevice(dev: PciDevice): bool =
  if dev.vendorId != 0x1AF4'u16:
    return false
  dev.deviceId == 0x1001'u16 or dev.deviceId == 0x1042'u16 or
    dev.classCode == 0x01'u8

proc checkPattern(buf: pointer, value: uint8, reason: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< VirtioSectorSize:
    if p[i] != value:
      notifyTestFail(reason)

proc verifySector(buf: pointer, magic: string, reason: string) =
  let p = cast[ptr UncheckedArray[uint8]](buf)
  for i in 0 ..< magic.len:
    if p[i] != uint8(ord(magic[i])):
      notifyTestFail(reason)
  for i in magic.len ..< VirtioSectorSize:
    if p[i] != uint8((i * 11 + 3) and 0xFF):
      notifyTestFail(reason)

proc histogramTotal(stats: NotifyStats): uint64 =
  for i in 0 ..< NotifyHistogramBuckets:
    result = notifySatAdd(result, stats.latencyHistogram[i])

proc checkSnapshot(stats: NotifyStats, mode: VirtioBlkMode,
                   wantPath: NotifyPath, expectedRequests: uint64) =
  require(stats.requestCount == expectedRequests,
    "request count mismatch")
  require(stats.completedCount == expectedRequests,
    "completed count mismatch")
  require(stats.timeoutCount == 0'u64, "unexpected timeout count")
  require(stats.errorCount == 0'u64, "unexpected error count")
  require(stats.lastSubmitTsc > 0'u64 and
    stats.lastFirstCompletionTsc >= stats.lastSubmitTsc,
    "completion timestamp ordering mismatch")
  require(stats.lastRequestLatencyTsc > 0'u64 and
    stats.lastRequestLatencyTsc ==
      notifyElapsed(stats.lastSubmitTsc, stats.lastFirstCompletionTsc),
    "request latency mismatch")
  require(stats.lastRequestLatencyTsc <= stats.maxRequestLatencyTsc,
    "request latency exceeded max")
  require(stats.lastUsedIndex == uint16(expectedRequests),
    "used index mismatch")
  require(stats.maxUsedIndex >= stats.lastUsedIndex,
    "max used index mismatch")
  require(stats.histogramSkipped == 0'u64,
    "histogram skipped a live sample")
  require(histogramTotal(stats) == expectedRequests,
    "histogram sample count mismatch")
  require(notifySnapshotElapsedValid(stats),
    "live snapshot elapsed invariant failed")
  if wantPath == npPoll:
    require(stats.pollPathCount == expectedRequests,
      "poll path count mismatch")
    require(stats.interruptPathCount == 0'u64,
      "poll path recorded an interrupt completion")
    require(stats.pollSpinsTotal >= uint64(stats.lastPollSpins),
      "poll spin total mismatch")
    require(stats.lastTopHalfTsc == 0'u64 and
      stats.lastIrqToCompletionTsc == 0'u64 and
      stats.lastWakeToCompletionTsc == 0'u64,
      "poll path recorded interrupt timings")
  else:
    require(stats.interruptPathCount == expectedRequests,
      "interrupt path count mismatch")
    require(stats.pollPathCount == 0'u64,
      "interrupt path recorded a poll completion")
    require(stats.lastPollSpins == 0'u32,
      "interrupt path recorded poll spins")
    require(stats.interruptCount >= expectedRequests,
      "interrupt count mismatch")
    require(stats.lastTopHalfTsc > 0'u64 and
      stats.lastIrqToCompletionTsc > 0'u64 and
      stats.lastDeferredCompletionTsc > 0'u64 and
      stats.lastWakeToCompletionTsc > 0'u64,
      "interrupt path timing is zero")
    require(stats.lastIrqToCompletionTsc <= stats.maxIrqToCompletionTsc and
      stats.lastTopHalfTsc <= stats.maxTopHalfTsc and
      stats.lastWakeToCompletionTsc <= stats.maxWakeToCompletionTsc,
      "interrupt timing exceeded max")
  if mode == vbmHybrid and wantPath == npInterrupt:
    require(stats.hybridFallbackCount == expectedRequests,
      "hybrid fallback count mismatch")
  else:
    require(stats.hybridFallbackCount == 0'u64,
      "unexpected hybrid fallback count")

proc runLiveMode(dev: PciDevice, mode: VirtioBlkMode, budget: uint32,
                 wantPath: NotifyPath, label: string) =
  discard serial.writeString("NOTIFY: start ")
  discard serial.writeString(label)
  discard serial.writeString("\n")
  var blk: VirtioBlkDevice
  require(virtioBlkInit(dev, blk, mode, budget) == vbOk,
    "virtio-blk mode init failed")
  let vector = if mode == vbmPoll: 0'u8 else: virtioBlkIrqVector(blk)
  require(blk.mode == mode and
    (mode != vbmHybrid or blk.hybridPollBudget == budget),
    "device did not retain the selected notification policy")
  if mode == vbmPoll:
    require(not blk.irqOwned and not blk.msix.mapped,
      "poll mode claimed an IRQ or MSI-X table")
  else:
    require(blk.irqOwned and blk.msix.mapped,
      "interrupt-capable mode did not claim IRQ/MSI-X")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease authority state mismatch after init")
  var initial = virtioBlkNotifySnapshot(blk)
  require(initial.requestCount == 0'u64 and
    initial.completedCount == 0'u64, "new device had stale stats")

  var sector0: array[VirtioSectorSize, uint8]
  require(virtioBlkReadSector(blk, 0'u64, addr sector0[0]) == vbOk,
    "mode sector 0 read failed")
  checkPattern(addr sector0[0], 0xA5'u8, "mode sector 0 pattern mismatch")
  var snap = virtioBlkNotifySnapshot(blk)
  checkSnapshot(snap, mode, wantPath, 1'u64)
  if mode == vbmPoll or (mode == vbmHybrid and wantPath == npPoll):
    require(snap.interruptCount == 0'u64,
      "poll completion ran the top half")
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease state mismatch after read")

  var signature: array[VirtioSectorSize, uint8]
  const Magic = "KATANA-NOTIFY-11"
  for i in 0 ..< Magic.len:
    signature[i] = uint8(ord(Magic[i]))
  for i in Magic.len ..< VirtioSectorSize:
    signature[i] = uint8((i * 11 + 3) and 0xFF)
  require(virtioBlkWriteSector(blk, 1'u64, addr signature[0]) == vbOk,
    "mode sector 1 write failed")
  var verify: array[VirtioSectorSize, uint8]
  require(virtioBlkReadSector(blk, 1'u64, addr verify[0]) == vbOk,
    "mode sector 1 readback failed")
  verifySector(addr verify[0], Magic, "mode sector 1 readback mismatch")
  snap = virtioBlkNotifySnapshot(blk)
  checkSnapshot(snap, mode, wantPath, 3'u64)
  require(dmaLeaseCountInState(dlsQueued) == VirtioBlkQueuedAtInit and
    dmaLeaseCountInState(dlsLeased) == VirtioBlkLeasedAtInit,
    "lease state mismatch after write")
  if mode != vbmPoll and blk.spuriousIrqCount != 0'u64:
    notifyTestFail("mode saw a spurious interrupt")
  if mode != vbmPoll and blk.duplicateIrqCount != 0'u64:
    notifyTestFail("mode saw a duplicate interrupt")

  discard serial.writeString("NOTIFY: mode=")
  discard serial.writeString(label)
  discard serial.writeString(" path=")
  if wantPath == npPoll:
    discard serial.writeString("poll")
  else:
    discard serial.writeString("interrupt")
  discard serial.writeString(" req=")
  writeDec(snap.requestCount)
  discard serial.writeString(" done=")
  writeDec(snap.completedCount)
  discard serial.writeString(" err=")
  writeDec(snap.errorCount)
  discard serial.writeString(" timeout=")
  writeDec(snap.timeoutCount)
  discard serial.writeString(" spins=")
  writeDec(uint64(snap.lastPollSpins))
  discard serial.writeString(" intr=")
  writeDec(snap.interruptCount)
  discard serial.writeString(" fallback=")
  writeDec(snap.hybridFallbackCount)
  discard serial.writeString(" topTsc=")
  writeDec(snap.lastTopHalfTsc)
  discard serial.writeString(" irqToDefer=")
  writeDec(snap.lastIrqToCompletionTsc)
  discard serial.writeString(" wakeToComp=")
  writeDec(snap.lastWakeToCompletionTsc)
  discard serial.writeString(" maxReq=")
  writeDec(snap.maxRequestLatencyTsc)
  discard serial.writeString(" hist0=")
  writeDec(snap.latencyHistogram[0])
  discard serial.writeString(" hist=")
  writeDec(histogramTotal(snap))
  discard serial.writeString("\n")

  virtioBlkShutdown(blk)
  require(dmaLeaseCount() == 0 and
    dmaLeaseCountInState(dlsQueued) == 0 and
    dmaLeaseCountInState(dlsRetiring) == 0,
    "shutdown leaked DMA leases")
  require(not blk.irqOwned and not blk.msix.mapped,
    "shutdown left IRQ or MSI-X state")
  require(vector == 0'u8 or not apicVectorPending(vector),
    "shutdown left the device vector pending")

proc runLiveTests() =
  require(pciInit() == pcOk, "PCI ECAM init failed")
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  require(pciEnumerate(devices, count, total) == pcOk,
    "PCI enumeration failed")
  var selected = -1
  for i in 0 ..< count:
    if not isVirtioBlockDevice(devices[i]):
      continue
    var capacity = 0'u64
    if virtioProbeBlkCapacity(devices[i], capacity) == vbOk and
        capacity == ExpectedTestDiskSectors:
      selected = i
      break
  require(selected >= 0, "no 1 MiB virtio-blk test disk found")
  let dev = devices[selected]

  runLiveMode(dev, vbmPoll, 0'u32, npPoll, "poll")
  runLiveMode(dev, vbmInterrupt, 0'u32, npInterrupt, "interrupt")
  runLiveMode(dev, vbmHybrid, HybridPollTestBudget, npPoll, "hybrid-poll")
  runLiveMode(dev, vbmHybrid, 0'u32, npInterrupt, "hybrid-fallback")

proc runNotifySelfTest() =
  testModel()
  if KatanaNotifyTest == 1:
    runLiveTests()
  discard serial.writeString("KATANA: NOTIFY OK\n")
  katanaHalt()

proc notifyTestVariant*(): int =
  when KatanaNotifyTest >= 0:
    KatanaNotifyTest
  else:
    -1

proc runNotifyTest*(which: int) =
  case which
  of 0:
    if irqsEnabled():
      notifyTestFail("IF is set before notify model test")
    runNotifySelfTest()
  of 1:
    if irqsEnabled():
      notifyTestFail("IF is set before notify live test")
    require(apicInitialized(), "Local APIC is not initialized")
    runNotifySelfTest()
  else:
    notifyTestFail("bad notify test variant")
