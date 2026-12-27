## Local APIC timer calibration against polled PIT channel 2, periodic tick
## delivery, monotonic uptime accounting, and the time self-test.

import ./exceptions
import ./apic
import ./serial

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

  TimerTickHz = 100'u64
  TimerPeriodNs = 1_000_000_000'u64 div TimerTickHz
  MinLapicHz = 100_000'u64
  MaxLapicHz = 2_000_000_000'u64
  TimeRefRounds = 4
  TimeRefExpectedTicks =
    (uint64(TimeRefRounds) * 50'u64 * TimerTickHz) div 1000'u64
  TimeRefToleranceTicks = 4'u64

  KatanaTimeTest {.intdefine.} = -1

type
  TimerError* = enum
    teOk,
    teApicNotInitialized,
    teIrqRegisterFailed,
    tePitTimeout,
    teNoTimerCounts,
    teImplausibleRate,
    teTickCountRange

  ClockSnapshot* = object
    ticks*: uint64
    nanoseconds*: uint64

var
  lapicHzValue {.volatile.}: uint64 = 0
  timerReloadValue = 0'u32
  tickCountValue {.volatile.}: uint64 = 0
  timerReady = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc outb(port: uint16, value: uint8)
  {.importc: "katana_outb", cdecl.}
proc inb(port: uint16): uint8 {.importc: "katana_inb", cdecl.}

proc timerIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  discard frame
  tickCountValue = tickCountValue + 1'u64
  apicEoi()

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

proc calibrateLapicTimer(): TimerError =
  apicTimerStop()
  apicTimerSetDivider(ApicTimerDiv1)
  pitPrepareOneShot(PitCalibrationCount)
  apicTimerSetLvt(uint32(TimerVector) or ApicLvtMask)
  apicTimerSetInitial(0xFFFFFFFF'u32)
  pitGateHigh()
  let waitErr = pitWaitOutput(PitSpinLimit)
  let remaining = apicTimerCurrent()
  apicTimerStop()
  if waitErr != teOk:
    return waitErr
  let elapsed = uint64(0xFFFFFFFF'u32) - uint64(remaining)
  if elapsed == 0'u64:
    return teNoTimerCounts
  let hz = (elapsed * PitFrequencyHz) div uint64(PitCalibrationCount)
  if hz < MinLapicHz or hz > MaxLapicHz:
    return teImplausibleRate
  lapicHzValue = hz
  teOk

proc timerInit*(): TimerError =
  if timerReady:
    return teOk
  if not apicInitialized():
    return teApicNotInitialized
  if not registerIrqHandler(int(TimerVector), timerIrq):
    return teIrqRegisterFailed
  let calErr = calibrateLapicTimer()
  if calErr != teOk:
    return calErr
  let reload64 = lapicHzValue div TimerTickHz
  if reload64 == 0'u64 or reload64 > uint64(0xFFFFFFFF'u32):
    return teTickCountRange
  timerReloadValue = uint32(reload64)
  apicTimerStop()
  apicTimerSetDivider(ApicTimerDiv1)
  apicTimerSetLvt(uint32(TimerVector) or ApicLvtTimerPeriodic)
  apicTimerSetInitial(timerReloadValue)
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
  discard serial.writeString("\n")
  katanaHalt()

proc ticksToNs*(tickCount: uint64): uint64 =
  if tickCount > 0xFFFFFFFFFFFFFFFF'u64 div TimerPeriodNs:
    return 0xFFFFFFFFFFFFFFFF'u64
  tickCount * TimerPeriodNs

proc clockNow*(): ClockSnapshot =
  let flags = irqSave()
  let currentTicks = tickCountValue
  let ns = ticksToNs(currentTicks)
  irqRestore(flags)
  ClockSnapshot(ticks: currentTicks, nanoseconds: ns)

proc ticks*(): uint64 {.inline.} =
  clockNow().ticks

proc uptimeNs*(): uint64 {.inline.} =
  clockNow().nanoseconds

proc lapicHz*(): uint64 {.inline.} =
  lapicHzValue

proc timerInitialized*(): bool {.inline.} =
  timerReady

proc pitWaitWithInterrupts(rounds: int): TimerError =
  ## Maskable interrupts stay enabled during the polled PIT waits so the
  ## periodic timer ISR can advance the tick counter as an independent
  ## reference against the PIT deadline.
  irqEnable()
  for _ in 0 ..< rounds:
    pitPrepareOneShot(PitMeasureCount)
    pitGateHigh()
    var spins = PitSpinLimit
    while (inb(PitGatePort) and PitOutput2) == 0'u8:
      if spins == 0'u32:
        irqDisable()
        return tePitTimeout
      dec spins
  irqDisable()
  teOk

proc timeTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: TIME FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc runTimeSelfTest() =
  let flags = irqSave()
  if (flags and (1'u64 shl 9)) != 0'u64:
    irqRestore(flags)
    timeTestFail("IF is set before time self-test")
  irqRestore(flags)
  if not timerReady:
    timeTestFail("timer is not initialized")
  let hz = lapicHzValue
  if hz < MinLapicHz or hz > MaxLapicHz:
    timeTestFail("calibrated rate is outside accepted range")
  if timerReloadValue == 0'u32 or
      timerReloadValue != uint32(hz div TimerTickHz):
    timeTestFail("timer reload does not match calibrated rate")

  let lvt = apicTimerReadLvt()
  if (lvt and ApicLvtMask) != 0'u32:
    timeTestFail("timer LVT entry is masked")
  if (lvt and ApicLvtTimerPeriodic) == 0'u32:
    timeTestFail("timer LVT entry is not periodic")
  if (lvt and 0xFF'u32) != uint32(TimerVector):
    timeTestFail("timer LVT vector is wrong")

  let beforeWake = ticks()
  waitForInterrupt()
  let afterWake = ticks()
  if afterWake <= beforeWake:
    timeTestFail("sti; hlt was not woken by the timer IRQ")

  let start = clockNow()
  let refErr = pitWaitWithInterrupts(TimeRefRounds)
  let finish = clockNow()
  if refErr != teOk:
    timeTestFail("PIT reference wait timed out")
  if apicInServicePending():
    timeTestFail("timer EOI did not clear in-service state")
  if finish.ticks < start.ticks:
    timeTestFail("tick counter moved backwards")
  let deltaTicks = finish.ticks - start.ticks
  if deltaTicks < TimeRefExpectedTicks - TimeRefToleranceTicks or
      deltaTicks > TimeRefExpectedTicks + TimeRefToleranceTicks:
    timeTestFail("timer ticks disagree with PIT reference")
  let nsDelta = finish.nanoseconds - start.nanoseconds
  if nsDelta != deltaTicks * TimerPeriodNs:
    timeTestFail("uptime nanoseconds disagree with tick conversion")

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
