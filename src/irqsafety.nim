## Interrupt-safety contract and telemetry self-test.

import ./exceptions
import ./apic
import ./telemetry
import ./serial

const
  KatanaIrqSafetyTest {.intdefine.} = -1
  BurstIpis = 32

var
  safetyIpiCount {.volatile.}: uint64 = 0
  safetyIpiVectorBad {.volatile.}: bool = false
  safetySawContext {.volatile.}: bool = false
  safetySawEnabled {.volatile.}: bool = false
  safetySawDepth {.volatile.}: uint32 = 99'u32

proc katanaHalt() {.importc: "katana_halt", noreturn.}

proc safetyFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: IRQSAFE FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc safetyIpiIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  if frame.vector != uint64(SelfIpiVector):
    safetyIpiVectorBad = true
  safetySawContext = irqInInterruptContext()
  safetySawEnabled = irqsEnabled()
  safetySawDepth = irqOffDepth()
  safetyIpiCount = safetyIpiCount + 1'u64
  discard apicEoi()

proc runIrqSafetySelfTest() =
  if irqsEnabled():
    safetyFail("IF is set before interrupt-safety self-test")
  if not apicInitialized():
    safetyFail("Local APIC is not initialized")
  if irqAuditSnapshot().depth != 0'u32:
    safetyFail("guard depth is nonzero at self-test start")

  var g1 = irqLock()
  if irqsEnabled():
    safetyFail("IF enabled inside outer guard")
  var g2 = irqLock()
  if irqsEnabled():
    safetyFail("IF enabled inside nested guard")
  let mid = irqAuditSnapshot()
  if mid.depth != 2'u32:
    safetyFail("nested guard depth is wrong")
  irqUnlock(g2)
  if irqsEnabled():
    safetyFail("inner unlock enabled interrupts")
  let afterInner = irqAuditSnapshot()
  if afterInner.depth != 1'u32:
    safetyFail("outer guard lost track after inner unlock")
  irqUnlock(g1)
  if irqsEnabled():
    safetyFail("outer unlock enabled interrupts when saved IF was clear")
  let afterOuter = irqAuditSnapshot()
  if afterOuter.depth != 0'u32:
    safetyFail("guard depth did not return to zero")
  if afterOuter.maxDepth < 2'u32:
    safetyFail("guard max depth was not tracked")

  let beforeUnbalanced = irqAuditSnapshot()
  var badGuard = irqLock()
  irqUnlock(badGuard)
  irqUnlock(badGuard)
  let afterUnbalanced = irqAuditSnapshot()
  if afterUnbalanced.unbalancedUnlocks !=
      beforeUnbalanced.unbalancedUnlocks + 1'u64:
    safetyFail("unbalanced unlock was not recorded")
  if afterUnbalanced.depth != 0'u32 or irqsEnabled():
    safetyFail("unbalanced unlock corrupted guard state")

  let beforeWait = irqAuditSnapshot()
  var waitGuard = irqLock()
  waitForInterrupt()
  let waitAudit = irqAuditSnapshot()
  if waitAudit.waitWhileMasked != beforeWait.waitWhileMasked + 1'u64:
    safetyFail("wait-for-interrupt while masked was not recorded")
  if waitAudit.depth != 1'u32 or irqsEnabled():
    safetyFail("wait-for-interrupt while masked corrupted guard state")
  irqUnlock(waitGuard)

  let beforeEoi = irqAuditSnapshot()
  if apicEoi():
    safetyFail("EOI outside an interrupt handler succeeded")
  let afterEoi = irqAuditSnapshot()
  if afterEoi.eoiViolations != beforeEoi.eoiViolations + 1'u64:
    safetyFail("EOI outside handler was not recorded")

  let beforeExcReg = irqAuditSnapshot()
  if registerIrqHandler(3, safetyIpiIrq):
    safetyFail("registered a handler on an exception vector")
  let afterExcReg = irqAuditSnapshot()
  if afterExcReg.exceptionRegistrations !=
      beforeExcReg.exceptionRegistrations + 1'u64:
    safetyFail("exception-vector registration was not recorded")

  if not registerIrqHandler(int(SelfIpiVector), safetyIpiIrq):
    safetyFail("could not register self-IPI handler")
  let afterReg = irqAuditSnapshot()
  if registerIrqHandler(int(SelfIpiVector), safetyIpiIrq):
    safetyFail("accepted a duplicate handler registration")
  let afterDup = irqAuditSnapshot()
  if afterDup.duplicateRegistrations !=
      afterReg.duplicateRegistrations + 1'u64:
    safetyFail("duplicate handler registration was not recorded")

  safetyIpiCount = 0'u64
  safetyIpiVectorBad = false
  safetySawContext = false
  safetySawEnabled = true
  safetySawDepth = 99'u32
  if not apicSendSelfIpi(SelfIpiVector):
    safetyFail("could not send self-IPI")
  waitForInterrupt()
  if safetyIpiCount != 1'u64 or safetyIpiVectorBad:
    safetyFail("self-IPI handler did not run once with the right vector")
  if not safetySawContext:
    safetyFail("handler did not see interrupt context")
  if safetySawEnabled:
    safetyFail("IF was enabled inside the handler")
  if safetySawDepth != 0'u32:
    safetyFail("handler saw a held guard depth")
  if apicInServicePending():
    safetyFail("self-IPI EOI did not clear in-service state")
  if irqAuditSnapshot().eoiViolations != afterDup.eoiViolations:
    safetyFail("valid handler EOI was counted as a violation")

  telemetryReset()
  safetyIpiCount = 0'u64
  for _ in 0 ..< BurstIpis:
    if not apicSendSelfIpi(SelfIpiVector):
      safetyFail("self-IPI burst send failed")
    waitForInterrupt()
  if safetyIpiCount != uint64(BurstIpis):
    safetyFail("self-IPI burst handler count mismatch")

  var stat: IrqVectorStat
  if not telemetryVectorStat(int(SelfIpiVector), stat):
    safetyFail("could not read self-IPI telemetry stat")
  if stat.count != uint64(BurstIpis):
    safetyFail("telemetry vector count mismatch")
  if stat.maxDurationTsc == 0'u64 or stat.lastDurationTsc == 0'u64:
    safetyFail("telemetry recorded a zero ISR duration")
  if telemetryTotalSamples() < uint64(BurstIpis):
    safetyFail("telemetry total sample count is too small")
  if telemetryRingCount() != IrqSampleCapacity:
    safetyFail("telemetry ring did not fill as expected")
  var sample: IrqSample
  if not telemetryRingSample(telemetryRingCount() - 1, sample):
    safetyFail("could not read telemetry ring sample")
  if sample.vector != uint16(SelfIpiVector):
    safetyFail("telemetry ring sample carried the wrong vector")
  if sample.durationTsc == 0'u64 or sample.exitTsc < sample.entryTsc:
    safetyFail("telemetry ring sample timestamps are invalid")
  if telemetryRingSample(IrqSampleCapacity, sample):
    safetyFail("telemetry ring accepted an out-of-range index")
  if apicInServicePending():
    safetyFail("self-IPI burst left in-service state pending")

  discard serial.writeString("KATANA: IRQSAFE OK\n")
  katanaHalt()

proc irqSafetyTestVariant*(): int =
  when KatanaIrqSafetyTest >= 0:
    KatanaIrqSafetyTest
  else:
    -1

proc runIrqSafetyTest*(which: int) =
  case which
  of 1:
    runIrqSafetySelfTest()
  else:
    safetyFail("bad irq-safety test variant")
