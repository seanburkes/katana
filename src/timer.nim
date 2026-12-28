## TSC-calibrated monotonic time, one-shot Local APIC timer deadlines, a fixed
## timer queue, tickless idle, and the time self-test.

import ./exceptions
import ./apic
import ./serial
import ./timerqueue

const
  PitFrequencyHz = 1_193_182'u64
  PitCommandPort = 0x43'u16
  PitChannel2Port = 0x42'u16
  PitGatePort = 0x61'u16
  PitGate2 = 0x01'u8
  PitOutput2 = 0x20'u8
  PitCalibrationCount = 11_932'u16 # ~10 ms at 1.193182 MHz
  PitMeasureCount = 59_659'u16 # ~50 ms at 1.193182 MHz
  PitSpinLimit = 100_000_000'u32

  ApicTimerDiv1 = 0xB'u32
  MaxTimerInitial = 0xFFFFFFFF'u32

  TimerTickHz = 100'u64
  TimerPeriodNs = 1_000_000_000'u64 div TimerTickHz
  MinLapicHz = 100_000'u64
  MaxLapicHz = 2_000_000_000'u64
  MinTscHz = 1_000_000'u64
  MaxTscHz = 10_000_000_000'u64
  TscCalibrationMaxTicks = 100_000_000'u64

  TimerOverrunThresholdNs = 10_000_000'u64 # 10 ms
  MaxTimerDrainPerIrq = 32

  TimeRefRounds = 4
  TimeRefExpectedNs = uint64(TimeRefRounds) * 50_000_000'u64
  TimeRefToleranceNs = 50_000_000'u64

  DeadlineTargetNs = 150_000_000'u64
  DeadlineMinNs = 100_000_000'u64
  DeadlineMaxNs = 500_000_000'u64
  MaskedDeadlineNs = 20_000_000'u64
  MaskedMinSpanNs = 80_000_000'u64
  DrainTestCallbacks = 40'u64

  KatanaTimeTest {.intdefine.} = -1

type
  TimerError* = enum
    teOk,
    teApicNotInitialized,
    teIrqRegisterFailed,
    tePitTimeout,
    teNoTimerCounts,
    teImplausibleRate,
    teTickCountRange,
    teNoTscCounts,
    teImplausibleTscRate

  ClockSnapshot* = object
    ticks*: uint64
    nanoseconds*: uint64

var
  lapicHzValue {.volatile.}: uint64 = 0
  tscHzValue {.volatile.}: uint64 = 0
  tscBaseValue {.volatile.}: uint64 = 0
  timerReady = false
  deadlineQueue: TimerQueue
  timerArmed {.volatile.}: bool = false
  timerArmedTargetNs {.volatile.}: uint64 = 0
  timerDrainActive {.volatile.}: bool = false
  timerIrqCountValue {.volatile.}: uint64 = 0
  lateIrqCountValue {.volatile.}: uint64 = 0
  overrunCountValue {.volatile.}: uint64 = 0
  deferredDrainCountValue {.volatile.}: uint64 = 0

  timeCbCount {.volatile.}: uint64 = 0
  timeCbCountA {.volatile.}: uint64 = 0
  timeCbCountB {.volatile.}: uint64 = 0
  drainCbCount {.volatile.}: uint64 = 0

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc outb(port: uint16, value: uint8)
  {.importc: "katana_outb", cdecl.}
proc inb(port: uint16): uint8 {.importc: "katana_inb", cdecl.}

proc overdue(nowNs, deadlineNs, thresholdNs: uint64): bool {.inline.} =
  nowNs > deadlineNs and (nowNs - deadlineNs) > thresholdNs

proc pitPrepareOneShot(count: uint16) =
  # Gate channel 2 low, program mode 0 (interrupt on terminal count), binary,
  # lobyte/hibyte on channel 2, then leave the gate for pitGateHigh().
  outb(PitGatePort, inb(PitGatePort) and 0xFC'u8)
  outb(PitCommandPort, 0xB0'u8)
  outb(PitChannel2Port, uint8(count and 0xFF'u16))
  outb(PitChannel2Port, uint8((count shr 8) and 0xFF'u16))

proc pitGateHigh() {.inline.} =
  outb(PitGatePort, (inb(PitGatePort) and 0xFC'u8) or PitGate2)

proc pitWaitOutput(limit: uint32): TimerError =
  var spins = limit
  while (inb(PitGatePort) and PitOutput2) == 0'u8:
    if spins == 0'u32:
      return tePitTimeout
    dec spins
  teOk

proc pitWaitNoIrq(rounds: int): TimerError =
  for _ in 0 ..< rounds:
    pitPrepareOneShot(PitMeasureCount)
    pitGateHigh()
    let err = pitWaitOutput(PitSpinLimit)
    if err != teOk:
      return err
  teOk

proc calibrateClocks(): TimerError =
  apicTimerStop()
  apicTimerSetDivider(ApicTimerDiv1)
  pitPrepareOneShot(PitCalibrationCount)
  apicTimerSetLvt(uint32(TimerVector) or ApicLvtMask)
  apicTimerSetInitial(0xFFFFFFFF'u32)
  pitGateHigh()
  let tscStart = readTsc()
  let waitErr = pitWaitOutput(PitSpinLimit)
  let tscEnd = readTsc()
  let remaining = apicTimerCurrent()
  apicTimerStop()
  if waitErr != teOk:
    return waitErr
  let elapsed = uint64(0xFFFFFFFF'u32) - uint64(remaining)
  if elapsed == 0'u64:
    return teNoTimerCounts
  let lapicHz = (elapsed * PitFrequencyHz) div uint64(PitCalibrationCount)
  if lapicHz < MinLapicHz or lapicHz > MaxLapicHz:
    return teImplausibleRate
  if tscEnd <= tscStart:
    return teNoTscCounts
  let tscElapsed = tscEnd - tscStart
  if tscElapsed > TscCalibrationMaxTicks:
    return teImplausibleTscRate
  let tscHz = (tscElapsed * PitFrequencyHz) div uint64(PitCalibrationCount)
  if tscHz < MinTscHz or tscHz > MaxTscHz:
    return teImplausibleTscRate
  lapicHzValue = lapicHz
  tscHzValue = tscHz
  teOk

proc tscTicksToNs*(tscTicks: uint64): uint64 =
  let hz = tscHzValue
  if hz == 0'u64:
    return 0'u64
  let whole = tscTicks div hz
  let rem = tscTicks mod hz
  if whole > 0xFFFFFFFFFFFFFFFF'u64 div 1_000_000_000'u64:
    return 0xFFFFFFFFFFFFFFFF'u64
  let wholeNs = whole * 1_000_000_000'u64
  let remNs = (rem * 1_000_000_000'u64) div hz
  if wholeNs > 0xFFFFFFFFFFFFFFFF'u64 - remNs:
    return 0xFFFFFFFFFFFFFFFF'u64
  wholeNs + remNs

proc tscNsNow(): uint64 =
  if tscHzValue == 0'u64:
    return 0'u64
  let now = readTsc()
  if now <= tscBaseValue:
    return 0'u64
  tscTicksToNs(now - tscBaseValue)

proc monotonicNsRaw*(): uint64 {.inline.} =
  ## Read calibrated monotonic time without taking an IRQ guard. Callers must
  ## run with interrupts disabled (task context holding a guard, IRQ/trap
  ## return path, or single-threaded boot).
  tscNsNow()

proc apicCountForDelay(delayNs: uint64): uint32 =
  let hz = lapicHzValue
  if hz == 0'u64:
    return 1'u32
  let maxTicks = uint64(MaxTimerInitial)
  let wholeSec = delayNs div 1_000_000_000'u64
  if wholeSec > maxTicks div hz:
    return MaxTimerInitial
  var ticks = wholeSec * hz
  let remNs = delayNs mod 1_000_000_000'u64
  ticks = ticks + (remNs * hz) div 1_000_000_000'u64
  if ticks == 0'u64:
    return 1'u32
  if ticks >= maxTicks:
    return MaxTimerInitial
  uint32(ticks)

proc programOneShotCount(count: uint32) =
  var c = count
  if c == 0'u32:
    c = 1'u32
  apicTimerStop()
  apicTimerSetDivider(ApicTimerDiv1)
  apicTimerSetLvt(uint32(TimerVector)) # unmasked, one-shot (mode bits clear)
  apicTimerSetInitial(c)

proc armNextLocked(nowNs: uint64) =
  var deadline: uint64
  if timerQueueNextDeadline(deadlineQueue, deadline):
    let delay =
      if deadline > nowNs: deadline - nowNs
      else: 0'u64
    programOneShotCount(apicCountForDelay(delay))
    timerArmed = true
    timerArmedTargetNs = deadline
  else:
    apicTimerStop()
    apicTimerSetDivider(ApicTimerDiv1)
    apicTimerSetLvt(uint32(TimerVector))
    timerArmed = false
    timerArmedTargetNs = 0'u64

proc timerIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  discard frame
  let handlerNow = tscNsNow()
  timerIrqCountValue = timerIrqCountValue + 1'u64
  if timerArmed and timerArmedTargetNs != 0'u64 and
      overdue(handlerNow, timerArmedTargetNs, TimerOverrunThresholdNs):
    lateIrqCountValue = lateIrqCountValue + 1'u64

  var drained = 0
  var limitHit = false
  timerDrainActive = true
  while drained < MaxTimerDrainPerIrq:
    var guard = irqLock()
    let now = tscNsNow()
    var item: TimerQueueItem
    let popped = timerQueuePopExpired(deadlineQueue, now, item)
    if not popped:
      irqUnlock(guard)
      break
    if overdue(now, item.deadlineNs, TimerOverrunThresholdNs):
      overrunCountValue = overrunCountValue + 1'u64
    irqUnlock(guard)
    item.callback(item.ctx)
    inc drained

  var guard = irqLock()
  timerDrainActive = false
  let nowAfter = tscNsNow()
  if drained >= MaxTimerDrainPerIrq:
    var nextDeadline: uint64
    if timerQueueNextDeadline(deadlineQueue, nextDeadline) and
        nextDeadline <= nowAfter:
      deferredDrainCountValue = deferredDrainCountValue + 1'u64
      programOneShotCount(1'u32)
      timerArmed = true
      timerArmedTargetNs = nowAfter
      limitHit = true
  if not limitHit:
    armNextLocked(nowAfter)
  irqUnlock(guard)
  discard apicEoi()

proc timerInit*(): TimerError =
  if timerReady:
    return teOk
  if not apicInitialized():
    return teApicNotInitialized
  initTimerQueue(deadlineQueue)
  if not registerIrqHandler(int(TimerVector), timerIrq):
    return teIrqRegisterFailed
  let calErr = calibrateClocks()
  if calErr != teOk:
    return calErr
  tscBaseValue = readTsc()
  apicTimerStop()
  apicTimerSetDivider(ApicTimerDiv1)
  apicTimerSetLvt(uint32(TimerVector)) # unmasked one-shot, stopped
  timerArmed = false
  timerArmedTargetNs = 0'u64
  timerReady = true
  teOk

proc bootFailTimer*(err: TimerError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of teOk: discard serial.writeString("no timer error")
  of teApicNotInitialized:
    discard serial.writeString("Local APIC is not initialized")
  of teIrqRegisterFailed:
    discard serial.writeString("could not register timer IRQ handler")
  of tePitTimeout:
    discard serial.writeString("PIT calibration wait timed out")
  of teNoTimerCounts:
    discard serial.writeString("Local APIC timer did not count")
  of teImplausibleRate:
    discard serial.writeString("calibrated Local APIC timer rate is implausible")
  of teTickCountRange:
    discard serial.writeString("timer tick reload count is out of range")
  of teNoTscCounts:
    discard serial.writeString("TSC did not advance during calibration")
  of teImplausibleTscRate:
    discard serial.writeString("calibrated TSC rate is implausible")
  discard serial.writeString("\n")
  katanaHalt()

proc rearmAfterQueueChange(nowNs: uint64) {.inline.} =
  if not timerDrainActive:
    armNextLocked(nowNs)

proc timerScheduleAt*(deadlineNs: uint64, callback: TimerCallback,
    ctx: pointer): TimerToken =
  var guard = irqLock()
  var token = 0'u32
  if timerReady:
    token = timerQueueInsert(deadlineQueue, deadlineNs, callback, ctx)
    if token != 0'u32:
      rearmAfterQueueChange(tscNsNow())
  irqUnlock(guard)
  token

proc timerScheduleAfter*(delayNs: uint64, callback: TimerCallback,
    ctx: pointer): TimerToken =
  var guard = irqLock()
  var token = 0'u32
  if timerReady:
    let now = tscNsNow()
    let deadline =
      if delayNs > 0xFFFFFFFFFFFFFFFF'u64 - now:
        0xFFFFFFFFFFFFFFFF'u64
      else:
        now + delayNs
    token = timerQueueInsert(deadlineQueue, deadline, callback, ctx)
    if token != 0'u32:
      rearmAfterQueueChange(now)
  irqUnlock(guard)
  token

proc timerCancel*(token: TimerToken): bool =
  var guard = irqLock()
  var cancelled = false
  if timerReady:
    cancelled = timerQueueCancel(deadlineQueue, token)
    if cancelled:
      rearmAfterQueueChange(tscNsNow())
  irqUnlock(guard)
  cancelled

proc timerReschedule*(token: TimerToken, newDeadlineNs: uint64): bool =
  var guard = irqLock()
  var updated = false
  if timerReady:
    updated = timerQueueUpdate(deadlineQueue, token, newDeadlineNs)
    if updated:
      rearmAfterQueueChange(tscNsNow())
  irqUnlock(guard)
  updated

proc timerPendingCount*(): int =
  var guard = irqLock()
  result = if timerReady: timerQueueCount(deadlineQueue) else: 0
  irqUnlock(guard)

proc timerIdleWaitOnce*() =
  ## Arm the next deadline (or stop the timer when idle) and sleep until the
  ## next interrupt. A deadline already due is armed with the minimum count so
  ## `sti; hlt` cannot sleep past it.
  if not timerReady:
    waitForInterrupt()
    return
  var guard = irqLock()
  let now = tscNsNow()
  var nextDeadline: uint64
  if timerQueueNextDeadline(deadlineQueue, nextDeadline) and nextDeadline <= now:
    programOneShotCount(1'u32)
    timerArmed = true
    timerArmedTargetNs = now
  else:
    armNextLocked(now)
  irqUnlock(guard)
  waitForInterrupt()

type TimerIdleHook* = proc() {.nimcall.}

var timerIdleHook: TimerIdleHook = nil

proc setTimerIdleHook*(hook: TimerIdleHook) =
  timerIdleHook = hook

proc timerIdleHookInstalled*(): bool {.inline.} =
  not timerIdleHook.isNil

proc timerIdleLoop*() {.noreturn.} =
  if not timerReady:
    idleForever()
  while true:
    if not timerIdleHook.isNil:
      timerIdleHook()
    timerIdleWaitOnce()

proc ticksToNs*(tickCount: uint64): uint64 =
  if tickCount > 0xFFFFFFFFFFFFFFFF'u64 div TimerPeriodNs:
    return 0xFFFFFFFFFFFFFFFF'u64
  tickCount * TimerPeriodNs

proc clockNow*(): ClockSnapshot =
  var guard = irqLock()
  let ns = tscNsNow()
  irqUnlock(guard)
  ClockSnapshot(ticks: ns div TimerPeriodNs, nanoseconds: ns)

proc ticks*(): uint64 {.inline.} =
  clockNow().ticks

proc uptimeNs*(): uint64 {.inline.} =
  clockNow().nanoseconds

proc lapicHz*(): uint64 {.inline.} =
  lapicHzValue

proc tscHz*(): uint64 {.inline.} =
  tscHzValue

proc timerInitialized*(): bool {.inline.} =
  timerReady

proc timerArmedState*(): bool {.inline.} =
  timerArmed

proc timerArmedTarget*(): uint64 {.inline.} =
  timerArmedTargetNs

proc timerIrqCount*(): uint64 {.inline.} =
  timerIrqCountValue

proc timerLateIrqCount*(): uint64 {.inline.} =
  lateIrqCountValue

proc timerOverrunCount*(): uint64 {.inline.} =
  overrunCountValue

proc timerDeferredDrainCount*(): uint64 {.inline.} =
  deferredDrainCountValue

proc timeCbNoop(ctx: pointer) {.nimcall.} =
  discard ctx

proc timeCbIncrement(ctx: pointer) {.nimcall.} =
  let p = cast[ptr uint64](ctx)
  p[] = p[] + 1'u64

proc drainTestCallback(ctx: pointer) {.nimcall.} =
  discard ctx
  drainCbCount = drainCbCount + 1'u64
  if drainCbCount < DrainTestCallbacks:
    discard timerScheduleAt(0'u64, drainTestCallback, nil)

proc timeTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: TIME FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc runTimerQueueUnitTests() =
  var q: TimerQueue
  initTimerQueue(q)
  var deadline = 0'u64
  var item: TimerQueueItem
  if timerQueueCount(q) != 0 or timerQueueNextDeadline(q, deadline) or
      timerQueuePopExpired(q, 0'u64, item):
    timeTestFail("fresh timer queue is not empty")
  if timerQueueInsert(q, 10'u64, nil, nil) != 0'u32:
    timeTestFail("timer queue accepted a nil callback")
  if timerQueueCancel(q, 0'u32) or timerQueueUpdate(q, 0'u32, 1'u64):
    timeTestFail("timer queue accepted token 0")

  var tokens: array[TimerQueueCapacity, TimerToken]
  for i in 0 ..< TimerQueueCapacity:
    tokens[i] = timerQueueInsert(q, uint64(1000 + i), timeCbNoop, nil)
    if tokens[i] == 0'u32:
      timeTestFail("timer queue insert failed before capacity")
  if timerQueueCount(q) != TimerQueueCapacity:
    timeTestFail("timer queue count mismatch at capacity")
  if timerQueueInsert(q, 5000'u64, timeCbNoop, nil) != 0'u32:
    timeTestFail("timer queue accepted an entry past capacity")
  if not timerQueueCancel(q, tokens[3]) or timerQueueCancel(q, tokens[3]):
    timeTestFail("timer queue cancel semantics are wrong")
  if timerQueueCount(q) != TimerQueueCapacity - 1:
    timeTestFail("timer queue count mismatch after cancel")
  if timerQueueInsert(q, 5000'u64, timeCbNoop, nil) == 0'u32:
    timeTestFail("timer queue did not reuse a cancelled slot")
  if not timerQueueUpdate(q, tokens[2], 500'u64):
    timeTestFail("timer queue update failed for a live token")
  if timerQueueUpdate(q, 9999'u32, 1'u64):
    timeTestFail("timer queue updated an unknown token")
  if not timerQueueNextDeadline(q, deadline) or deadline != 500'u64:
    timeTestFail("timer queue did not pick the updated earliest deadline")

  var ties: TimerQueue
  initTimerQueue(ties)
  let tieA = timerQueueInsert(ties, 100'u64, timeCbNoop, nil)
  let tieB = timerQueueInsert(ties, 100'u64, timeCbNoop, nil)
  let tieC = timerQueueInsert(ties, 100'u64, timeCbNoop, nil)
  if timerQueuePopExpired(ties, 99'u64, item):
    timeTestFail("timer queue popped an unexpired entry")
  if not timerQueuePopExpired(ties, 100'u64, item) or item.token != tieA:
    timeTestFail("timer queue tie order wrong for first entry")
  if not timerQueuePopExpired(ties, 100'u64, item) or item.token != tieB:
    timeTestFail("timer queue tie order wrong for second entry")
  if not timerQueuePopExpired(ties, 100'u64, item) or item.token != tieC:
    timeTestFail("timer queue tie order wrong for third entry")
  if timerQueuePopExpired(ties, 100'u64, item):
    timeTestFail("timer queue popped an empty queue")

  var updateTies: TimerQueue
  initTimerQueue(updateTies)
  let uA = timerQueueInsert(updateTies, 200'u64, timeCbNoop, nil)
  let uB = timerQueueInsert(updateTies, 200'u64, timeCbNoop, nil)
  if not timerQueueUpdate(updateTies, uA, 200'u64):
    timeTestFail("timer queue same-deadline update failed")
  if not timerQueuePopExpired(updateTies, 200'u64, item) or item.token != uB:
    timeTestFail("updated entry did not move behind same-deadline entry")
  if not timerQueuePopExpired(updateTies, 200'u64, item) or item.token != uA:
    timeTestFail("updated entry was lost")

  var high: TimerQueue
  initTimerQueue(high)
  let highA = timerQueueInsert(high, 0xFFFFFFFFFFFFFFF5'u64, timeCbNoop, nil)
  let highB = timerQueueInsert(high, 0xFFFFFFFFFFFFFFFF'u64, timeCbNoop, nil)
  if not timerQueueNextDeadline(high, deadline) or
      deadline != 0xFFFFFFFFFFFFFFF5'u64:
    timeTestFail("timer queue near-max deadline ordering failed")
  if not timerQueuePopExpired(high, 0xFFFFFFFFFFFFFFF5'u64, item) or
      item.token != highA:
    timeTestFail("timer queue near-max deadline pop failed")
  if not timerQueuePopExpired(high, 0xFFFFFFFFFFFFFFFF'u64, item) or
      item.token != highB:
    timeTestFail("timer queue max deadline pop failed")

  var wrap: TimerQueue
  initTimerQueue(wrap)
  timerQueueSetNextTokenForTest(wrap, 0xFFFFFFFF'u32)
  let wrapA = timerQueueInsert(wrap, 1'u64, timeCbNoop, nil)
  let wrapB = timerQueueInsert(wrap, 2'u64, timeCbNoop, nil)
  if wrapA != 0xFFFFFFFF'u32 or wrapB != 1'u32:
    timeTestFail("timer token wrap did not skip zero")

proc waitForCallbackCount(counter: ptr uint64, target: uint64): bool =
  var iterations = 0
  while counter[] < target:
    if iterations >= 1000:
      return false
    waitForInterrupt()
    inc iterations
  true

proc runTimeSelfTest() =
  if irqsEnabled():
    timeTestFail("IF is set before time self-test")
  if not timerReady:
    timeTestFail("timer is not initialized")
  let hz = lapicHzValue
  if hz < MinLapicHz or hz > MaxLapicHz:
    timeTestFail("calibrated LAPIC rate is outside accepted range")
  let tscRate = tscHzValue
  if tscRate < MinTscHz or tscRate > MaxTscHz:
    timeTestFail("calibrated TSC rate is outside accepted range")
  let lvt = apicTimerReadLvt()
  if (lvt and ApicLvtMask) != 0'u32:
    timeTestFail("timer LVT entry is masked")
  if (lvt and ApicLvtTimerPeriodic) != 0'u32:
    timeTestFail("timer LVT entry is not one-shot")
  if (lvt and 0xFF'u32) != uint32(TimerVector):
    timeTestFail("timer LVT vector is wrong")
  if timerArmedState() or timerPendingCount() != 0:
    timeTestFail("timer is armed before the time self-test")

  runTimerQueueUnitTests()

  let refStart = tscNsNow()
  let refErr = pitWaitNoIrq(TimeRefRounds)
  let refEnd = tscNsNow()
  if refErr != teOk:
    timeTestFail("PIT reference wait timed out")
  if refEnd <= refStart:
    timeTestFail("monotonic time did not advance during PIT wait")
  let refDelta = refEnd - refStart
  if refDelta < TimeRefExpectedNs - TimeRefToleranceNs or
      refDelta > TimeRefExpectedNs + TimeRefToleranceNs:
    timeTestFail("TSC elapsed time disagrees with PIT reference")

  timeCbCount = 0'u64
  let irqBefore = timerIrqCountValue
  let lateBefore = lateIrqCountValue
  let overrunBefore = overrunCountValue
  let scheduleStart = tscNsNow()
  let deadlineToken = timerScheduleAfter(
    DeadlineTargetNs, timeCbIncrement, cast[pointer](addr timeCbCount))
  if deadlineToken == 0'u32:
    timeTestFail("could not schedule deadline callback")
  if timerPendingCount() != 1:
    timeTestFail("deadline was not tracked in the timer queue")
  if not waitForCallbackCount(addr timeCbCount, 1'u64):
    timeTestFail("deadline callback did not run")
  let scheduleEnd = tscNsNow()
  if timeCbCount != 1'u64:
    timeTestFail("deadline callback ran more than once")
  let deadlineElapsed = scheduleEnd - scheduleStart
  if deadlineElapsed < DeadlineMinNs or deadlineElapsed > DeadlineMaxNs:
    timeTestFail("deadline elapsed time is outside tolerance")
  if timerIrqCountValue - irqBefore != 1'u64:
    timeTestFail("tickless idle took an unexpected number of timer IRQs")
  if overrunCountValue != overrunBefore:
    timeTestFail("normal deadline reported an overrun")
  if lateIrqCountValue != lateBefore:
    timeTestFail("normal timer IRQ reported late delivery")
  if timerPendingCount() != 0 or timerArmedState():
    timeTestFail("timer still armed with an empty queue")

  timeCbCountA = 0'u64
  timeCbCountB = 0'u64
  let tokenA = timerScheduleAfter(
    40_000_000'u64, timeCbIncrement, cast[pointer](addr timeCbCountA))
  let tokenB = timerScheduleAfter(
    80_000_000'u64, timeCbIncrement, cast[pointer](addr timeCbCountB))
  if tokenA == 0'u32 or tokenB == 0'u32:
    timeTestFail("could not schedule cancel/update callbacks")
  if not timerCancel(tokenA):
    timeTestFail("could not cancel scheduled callback")
  let updateStart = tscNsNow()
  if not timerReschedule(tokenB, updateStart + 60_000_000'u64):
    timeTestFail("could not reschedule callback")
  if not waitForCallbackCount(addr timeCbCountB, 1'u64):
    timeTestFail("rescheduled callback did not run")
  let updateElapsed = tscNsNow() - updateStart
  if timeCbCountA != 0'u64:
    timeTestFail("cancelled callback ran")
  if timeCbCountB != 1'u64:
    timeTestFail("rescheduled callback ran more than once")
  if updateElapsed < 30_000_000'u64 or updateElapsed > 400_000_000'u64:
    timeTestFail("rescheduled deadline elapsed time is outside tolerance")

  timeCbCount = 0'u64
  let dueStart = tscNsNow()
  let dueToken = timerScheduleAt(
    0'u64, timeCbIncrement, cast[pointer](addr timeCbCount))
  if dueToken == 0'u32:
    timeTestFail("could not schedule an already-due deadline")
  timerIdleWaitOnce()
  if timeCbCount != 1'u64:
    timeTestFail("already-due deadline did not fire on idle wait")
  let dueElapsed = tscNsNow() - dueStart
  if dueElapsed > 100_000_000'u64:
    timeTestFail("already-due deadline did not wake immediately")

  timeCbCount = 0'u64
  let overBefore = overrunCountValue
  let lateBeforeMasked = lateIrqCountValue
  let maskedStartNs = tscNsNow()
  let maskedToken = timerScheduleAfter(
    MaskedDeadlineNs, timeCbIncrement, cast[pointer](addr timeCbCount))
  if maskedToken == 0'u32:
    timeTestFail("could not schedule masked-deadline callback")
  var guard = irqLock()
  let maskedPitErr = pitWaitNoIrq(2)
  if maskedPitErr != teOk:
    irqUnlock(guard)
    timeTestFail("masked PIT wait timed out")
  irqUnlock(guard)
  let afterMaskNs = tscNsNow()
  if afterMaskNs - maskedStartNs < MaskedMinSpanNs:
    timeTestFail("masked interval was shorter than expected")
  if not waitForCallbackCount(addr timeCbCount, 1'u64):
    timeTestFail("masked deadline callback did not run after unmask")
  if overrunCountValue == overBefore:
    timeTestFail("late deadline did not increment overrun accounting")
  if lateIrqCountValue == lateBeforeMasked:
    timeTestFail("late timer IRQ did not increment late accounting")
  let maskedUptime = clockNow().nanoseconds
  if maskedUptime < afterMaskNs:
    timeTestFail("uptime moved backwards across masked interval")

  drainCbCount = 0'u64
  let deferredBefore = deferredDrainCountValue
  let drainToken = timerScheduleAt(0'u64, drainTestCallback, nil)
  if drainToken == 0'u32:
    timeTestFail("could not schedule drain-limit callback")
  if not waitForCallbackCount(addr drainCbCount, DrainTestCallbacks):
    timeTestFail("bounded drain callbacks did not complete")
  if drainCbCount != DrainTestCallbacks:
    timeTestFail("drain-limit callback count mismatch")
  if deferredDrainCountValue == deferredBefore:
    timeTestFail("drain limit did not defer remaining expired work")
  if timerPendingCount() != 0:
    timeTestFail("timer queue not empty after drain test")

  discard serial.writeString("KATANA: TIME OK\n")
  katanaHalt()

proc timeTestVariant*(): int =
  when KatanaTimeTest >= 0:
    KatanaTimeTest
  else:
    -1

proc runTimeTest*(which: int) =
  case which
  of 1:
    runTimeSelfTest()
  else:
    timeTestFail("bad time test variant")
