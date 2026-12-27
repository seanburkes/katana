## BSP Local APIC discovery/bring-up over the xAPIC MMIO interface, legacy PIC
## masking, EOI/IPI helpers, and the interrupt-delivery self-test.

import ./address
import ./exceptions
import ./paging
import ./serial
import ./acpi
import ./va

const
  PageSizeConst = PageSize

  PicMasterData = 0x21'u16
  PicSlaveData = 0xA1'u16

  MsrApicBase = 0x1B'u32
  ApicBaseAddrMask = 0xFFFFFF'u64 shl 12
  ApicBaseEnable = 1'u64 shl 11
  ApicBaseX2Apic = 1'u64 shl 10
  ApicBaseBsp = 1'u64 shl 8

  RegId = 0x20'u32
  RegVersion = 0x30'u32
  RegTpr = 0x80'u32
  RegEoi = 0xB0'u32
  RegSvr = 0xF0'u32
  RegIsrBase = 0x100'u32
  RegIrrBase = 0x200'u32
  RegEsr = 0x280'u32
  RegIcrLow = 0x300'u32
  RegIcrHigh = 0x310'u32
  RegLvtTimer = 0x320'u32
  RegLvtThermal = 0x330'u32
  RegLvtPerf = 0x340'u32
  RegLvtLint0 = 0x350'u32
  RegLvtLint1 = 0x360'u32
  RegLvtError = 0x370'u32
  RegTimerInitial = 0x380'u32
  RegTimerCurrent = 0x390'u32
  RegTimerDivide = 0x3E0'u32

  ApicLvtMask* = 1'u32 shl 16
  ApicLvtTimerPeriodic* = 1'u32 shl 17
  LvtMask = ApicLvtMask
  IcrDeliveryPending = 1'u32 shl 12
  IcrShorthandSelf = 1'u32 shl 18

  SpinLimit = 1_000_000

  KatanaIntrTest {.intdefine.} = -1

type
  ApicError* = enum
    apOk,
    apBadLapicBase,
    apPicMaskFailed,
    apMmioMapFailed,
    apX2ApicUnsupported,
    apApicBaseReadback,
    apBadVersion,
    apMadtIdMismatch,
    apCpuidIdMismatch,
    apIrqRegisterFailed,
    apTprReadback,
    apEsrPending,
    apSvrReadback,
    apSelfIpiFailed

var
  apicWindow: VaWindow
  lapicBaseVa = 0'u64
  lapicPhysValue = 0'u64
  lapicVersionValue = 0'u32
  lapicIdValue = 0'u8
  apicReady = false
  selfIpiCount {.volatile.}: uint64 = 0
  selfIpiVectorBad {.volatile.}: bool = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc mmioRead32(address: uint64): uint32
  {.importc: "katana_mmio_read32", cdecl.}
proc mmioWrite32(address: uint64, value: uint32)
  {.importc: "katana_mmio_write32", cdecl.}
proc readMsr(msr: uint32): uint64 {.importc: "katana_read_msr", cdecl.}
proc writeMsr(msr: uint32, value: uint64)
  {.importc: "katana_write_msr", cdecl.}
proc cpuidApicId(): uint32 {.importc: "katana_cpuid_apic_id", cdecl.}
proc testIpiRegs(): uint64 {.importc: "katana_test_ipi_regs", cdecl.}
proc outb(port: uint16, value: uint8)
  {.importc: "katana_outb", cdecl.}
proc inb(port: uint16): uint8 {.importc: "katana_inb", cdecl.}

proc regRead(offset: uint32): uint32 {.inline.} =
  mmioRead32(lapicBaseVa + uint64(offset))

proc regWrite(offset: uint32, value: uint32) {.inline.} =
  mmioWrite32(lapicBaseVa + uint64(offset), value)

proc apicEoi*(): bool {.inline.} =
  ## Write EOI only from an acknowledged real-interrupt handler. Misuse is
  ## recorded by the interrupt-safety audit instead of corrupting EOI state.
  if not apicReady:
    return false
  if not irqValidateEoi():
    return false
  regWrite(RegEoi, 0'u32)
  true

proc spuriousIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  ## Spurious interrupts are not entered in the ISR and need no EOI.
  discard frame

proc selfIpiIrq(frame: ptr ExceptionFrame) {.nimcall.} =
  if frame.vector != uint64(SelfIpiVector):
    selfIpiVectorBad = true
  selfIpiCount = selfIpiCount + 1'u64
  discard apicEoi()

proc picMaskAll*(): bool =
  outb(PicMasterData, 0xFF'u8)
  outb(PicSlaveData, 0xFF'u8)
  inb(PicMasterData) == 0xFF'u8 and inb(PicSlaveData) == 0xFF'u8

proc picMasked*(): bool {.inline.} =
  inb(PicMasterData) == 0xFF'u8 and inb(PicSlaveData) == 0xFF'u8

proc apicInit*(lapicPhys: uint64, expectedLapicId: uint8): ApicError =
  if apicReady:
    return apOk
  if lapicPhys == 0'u64 or not isPageAligned(lapicPhys):
    return apBadLapicBase
  if not picMaskAll():
    return apPicMaskFailed
  var window: VaWindow
  if vaAlloc(PageSizeConst, PageSizeConst, window) != vaOk:
    return apMmioMapFailed
  if mapMmioRange(window.base, lapicPhys, PageSizeConst) != pgOk:
    discard vaRelease(window)
    return apMmioMapFailed
  apicWindow = window
  lapicBaseVa = window.base
  lapicPhysValue = lapicPhys

  let msr = readMsr(MsrApicBase)
  if (msr and ApicBaseX2Apic) != 0'u64:
    return apX2ApicUnsupported
  let newBase =
    (msr and ApicBaseBsp) or
    (lapicPhys and ApicBaseAddrMask) or
    ApicBaseEnable
  writeMsr(MsrApicBase, newBase)
  let readBack = readMsr(MsrApicBase)
  let baseMask = ApicBaseAddrMask or ApicBaseEnable or ApicBaseX2Apic
  if (readBack and baseMask) !=
      ((lapicPhys and ApicBaseAddrMask) or ApicBaseEnable):
    return apApicBaseReadback

  if not registerIrqHandler(int(SpuriousVector), spuriousIrq):
    return apIrqRegisterFailed

  let version = regRead(RegVersion)
  if version == 0'u32 or (version and 0xFF'u32) < 0x10'u32:
    return apBadVersion
  let apicId = uint8((regRead(RegId) shr 24) and 0xFF'u32)
  if apicId != expectedLapicId:
    return apMadtIdMismatch
  let cpuId = uint8(cpuidApicId() and 0xFF'u32)
  if apicId != cpuId:
    return apCpuidIdMismatch

  regWrite(RegTpr, 0'u32)
  if regRead(RegTpr) != 0'u32:
    return apTprReadback
  regWrite(RegLvtTimer, uint32(TimerVector) or LvtMask)
  regWrite(RegLvtThermal, LvtMask)
  regWrite(RegLvtPerf, LvtMask)
  regWrite(RegLvtLint0, LvtMask)
  regWrite(RegLvtLint1, LvtMask)
  regWrite(RegLvtError, LvtMask)

  regWrite(RegEsr, 0'u32)
  if regRead(RegEsr) != 0'u32:
    return apEsrPending

  let svr = uint32(SpuriousVector) or (1'u32 shl 8)
  regWrite(RegSvr, svr)
  if (regRead(RegSvr) and 0x1FF'u32) != svr:
    return apSvrReadback

  lapicVersionValue = version
  lapicIdValue = apicId
  apicReady = true
  apOk

proc bootFailApic*(err: ApicError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of apOk: discard serial.writeString("no APIC error")
  of apBadLapicBase:
    discard serial.writeString("Local APIC base is invalid")
  of apPicMaskFailed:
    discard serial.writeString("legacy 8259 PIC could not be masked")
  of apMmioMapFailed:
    discard serial.writeString("Local APIC MMIO mapping failed")
  of apX2ApicUnsupported:
    discard serial.writeString("x2APIC mode is not supported")
  of apApicBaseReadback:
    discard serial.writeString("IA32_APIC_BASE readback mismatch")
  of apBadVersion:
    discard serial.writeString("Local APIC version is invalid")
  of apMadtIdMismatch:
    discard serial.writeString("Local APIC ID disagrees with MADT")
  of apCpuidIdMismatch:
    discard serial.writeString("Local APIC ID disagrees with CPUID")
  of apIrqRegisterFailed:
    discard serial.writeString("could not register spurious IRQ handler")
  of apTprReadback:
    discard serial.writeString("Local APIC TPR readback mismatch")
  of apEsrPending:
    discard serial.writeString("Local APIC error status is nonzero")
  of apSvrReadback:
    discard serial.writeString("Local APIC SVR readback mismatch")
  of apSelfIpiFailed:
    discard serial.writeString("Local APIC self-IPI timed out")
  discard serial.writeString("\n")
  katanaHalt()

proc apicInitialized*(): bool {.inline.} =
  apicReady

proc apicLapicPhys*(): uint64 {.inline.} =
  lapicPhysValue

proc apicLapicId*(): uint8 {.inline.} =
  lapicIdValue

proc apicReadSvr*(): uint32 {.inline.} = regRead(RegSvr)
proc apicReadTpr*(): uint32 {.inline.} = regRead(RegTpr)
proc apicReadEsr*(): uint32 {.inline.} = regRead(RegEsr)
proc apicVersion*(): uint32 {.inline.} = lapicVersionValue

proc apicInServicePending*(): bool =
  var slot = 0'u32
  while slot < 8'u32:
    if regRead(RegIsrBase + slot * 16'u32) != 0'u32:
      return true
    slot = slot + 1'u32
  false

proc apicVectorPending*(vector: uint8): bool =
  ## Read the xAPIC IRR bit for one vector without changing interrupt state.
  if not apicReady:
    return false
  let slot = uint32(vector) div 32'u32
  let bit = uint32(vector) mod 32'u32
  (regRead(RegIrrBase + slot * 16'u32) and (1'u32 shl bit)) != 0'u32

proc apicSendSelfIpi*(vector: uint8): bool =
  if not apicReady or vector == 0'u8:
    return false
  regWrite(RegIcrHigh, 0'u32)
  regWrite(RegIcrLow, uint32(vector) or IcrShorthandSelf)
  var spins = SpinLimit
  while (regRead(RegIcrLow) and IcrDeliveryPending) != 0'u32:
    if spins == 0:
      return false
    dec spins
  true

proc apicTimerSetDivider*(code: uint32) {.inline.} =
  regWrite(RegTimerDivide, code)

proc apicTimerSetLvt*(value: uint32) {.inline.} =
  regWrite(RegLvtTimer, value)

proc apicTimerReadLvt*(): uint32 {.inline.} =
  regRead(RegLvtTimer)

proc apicTimerSetInitial*(count: uint32) {.inline.} =
  regWrite(RegTimerInitial, count)

proc apicTimerCurrent*(): uint32 {.inline.} =
  regRead(RegTimerCurrent)

proc apicTimerStop*() {.inline.} =
  regWrite(RegTimerInitial, 0'u32)

proc intrTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: INTR FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc runInterruptSelfTest() =
  if irqsEnabled():
    intrTestFail("IF is set before interrupt self-test")
  if not apicInitialized():
    intrTestFail("Local APIC is not initialized")
  if not acpiInitialized():
    intrTestFail("ACPI is not initialized")
  let info = madtInfo()
  if info.lapicPhys != apicLapicPhys():
    intrTestFail("MADT and APIC Local APIC base disagree")
  if info.cpuCount != 1'u32 or info.bspApicId != apicLapicId():
    intrTestFail("MADT CPU entry does not match Local APIC")
  if not picMasked():
    intrTestFail("legacy 8259 PIC is not fully masked")

  var mappedPhys, mappedFlags: uint64
  if not lookupPage(lapicBaseVa, mappedPhys, mappedFlags):
    intrTestFail("Local APIC MMIO page is not mapped")
  if mappedPhys != apicLapicPhys():
    intrTestFail("Local APIC MMIO page maps the wrong frame")
  let flagMask = FlagPresent or FlagWritable or FlagUser or FlagNx or
    FlagPat or FlagPcd or FlagPwt
  let expectedFlags = FlagPresent or FlagWritable or FlagNx or FlagPcd
  if (mappedFlags and flagMask) != expectedFlags:
    intrTestFail("Local APIC MMIO permissions are wrong")

  if (apicReadSvr() and 0x1FF'u32) !=
      (uint32(SpuriousVector) or (1'u32 shl 8)):
    intrTestFail("Local APIC SVR is not enabled as expected")
  if apicReadTpr() != 0'u32:
    intrTestFail("Local APIC TPR is not zero")
  if apicVersion() == 0'u32:
    intrTestFail("Local APIC version is zero")
  if apicReadEsr() != 0'u32:
    intrTestFail("Local APIC ESR is nonzero")
  if not idtGatePresent(int(TimerVector)) or
      not idtGatePresent(int(SelfIpiVector)) or
      not idtGatePresent(int(SpuriousVector)):
    intrTestFail("external IDT gate is missing")

  acpiSelfTest()

  if not registerIrqHandler(int(SelfIpiVector), selfIpiIrq):
    intrTestFail("could not register self-IPI handler")
  selfIpiCount = 0'u64
  selfIpiVectorBad = false
  if not apicSendSelfIpi(SelfIpiVector):
    intrTestFail("could not send self-IPI")
  let regs = testIpiRegs()
  if regs != 1'u64:
    intrTestFail("registers were not preserved across self-IPI")
  if selfIpiCount != 1'u64:
    intrTestFail("self-IPI handler did not run exactly once")
  if selfIpiVectorBad:
    intrTestFail("self-IPI frame carried the wrong vector")
  if apicInServicePending():
    intrTestFail("self-IPI EOI did not clear in-service state")

  discard serial.writeString("KATANA: INTR OK\n")
  katanaHalt()

proc intrTestVariant*(): int =
  when KatanaIntrTest >= 0:
    KatanaIntrTest
  else:
    -1

proc runInterruptTest*(which: int) =
  case which
  of 1:
    runInterruptSelfTest()
  of 2:
    if not apicSendSelfIpi(0x30'u8):
      intrTestFail("could not send unhandled self-IPI")
    waitForInterrupt()
    intrTestFail("unhandled external vector returned")
  else:
    intrTestFail("bad interrupt test variant")
