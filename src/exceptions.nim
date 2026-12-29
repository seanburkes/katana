## Kernel-owned GDT, TSS, IDT, CPU exception dispatch, external-vector
## dispatch, and the interrupt-safety contract.
##
## Vectors 0-31 route CPU exceptions; vectors 32-255 route external interrupts
## to registered handlers. Interrupt gates clear IF on entry, so dispatch and
## handlers run with maskable interrupts disabled. The guard API
## (`irqLock`/`irqUnlock`) is nesting-aware and restores the outermost saved IF
## state; audit counters make contract violations observable.
##
## ISR contract (registered external handlers and timer callbacks):
## - runs with IF clear; never enable interrupts or call waitForInterrupt;
## - bounded work only: no serial output, allocation, or unbounded loops;
## - EOI only for an acknowledged real vector via apicEoi();
## - timer callbacks run inside the timer ISR before that EOI, so they must
##   obey the same bounded, interrupt-disabled rules.

import ./serial
import ./telemetry

const
  KernelCodeSelector* = 0x08'u16
  KernelDataSelector* = 0x10'u16
  TssSelector* = 0x18'u16
  # GDT indices 5 and 6; descriptors carry DPL 3, selectors are RPL 0 forms.
  UserDataSelector* = 0x28'u16
  UserCodeSelector* = 0x30'u16
  UserDataSelectorRpl3* = 0x2B'u16
  UserCodeSelectorRpl3* = 0x33'u16

  TssSize = 104
  DfIstIndex = 1'u64

  IdtInterruptGate = 0x8E'u64 # present, DPL 0, 64-bit interrupt gate
  IdtUserInterruptGate = 0xEE'u64 # present, DPL 3, 64-bit interrupt gate

  TimerVector* = 0x20'u8
  SelfIpiVector* = 0x21'u8
  YieldVector* = 0x22'u8
  SyscallVector* = 0x80'u8
  SpuriousVector* = 0xFF'u8

  RflagsInterruptEnable = 1'u64 shl 9

  KatanaExcTest {.intdefine.} = -1

type
  ExceptionFrame* = object
    r15*, r14*, r13*, r12*, r11*, r10*, r9*, r8*: uint64
    rbp*, rdi*, rsi*, rdx*, rcx*, rbx*, rax*: uint64
    vector*: uint64
    errorCode*: uint64
    rip*: uint64
    cs*: uint64
    rflags*: uint64

  IrqHandler* = proc(frame: ptr ExceptionFrame) {.nimcall.}
  SyscallHandler* = proc(frame: ptr ExceptionFrame) {.nimcall.}
  UserFaultHook* = proc(frame: ptr ExceptionFrame, vector: int) {.nimcall.}
  KernelFaultHook* = proc(frame: ptr ExceptionFrame, vector: int): bool
    {.nimcall.}
  IrqWaitPredicate* = proc(ctx: pointer): bool {.nimcall.}
  TrapReturnHook* = proc(frame: ptr ExceptionFrame,
    vector: int): ptr ExceptionFrame {.nimcall.}

  IrqGuard* = object
    active*: bool
    depth*: uint32

  IrqAudit* = object
    depth*: uint32
    maxDepth*: uint32
    lockCount*: uint64
    unlockCount*: uint64
    unbalancedUnlocks*: uint64
    waitWhileMasked*: uint64
    waitInIrq*: uint64
    eoiViolations*: uint64
    duplicateRegistrations*: uint64
    exceptionRegistrations*: uint64
    nestedIrqEntries*: uint64
    irqWhileLockedEntries*: uint64
    yieldVectorRegistrations*: uint64

static:
  doAssert sizeof(ExceptionFrame) == 160

var
  katanaGdt {.align: 16.}: array[7, uint64]
  katanaTss {.align: 16.}: array[TssSize, uint8]
  katanaIdt {.align: 16.}: array[256, array[2, uint64]]
  irqHandlers: array[256, IrqHandler]
  syscallHandler: SyscallHandler
  userFaultHook: UserFaultHook
  kernelFaultHook: KernelFaultHook
  trapReturnHook: TrapReturnHook

  irqDepthValue {.volatile.}: uint32 = 0
  irqSavedFlagsValue {.volatile.}: uint64 = 0
  irqMaxDepthValue {.volatile.}: uint32 = 0
  irqLockCount {.volatile.}: uint64 = 0
  irqUnlockCount {.volatile.}: uint64 = 0
  irqUnbalancedUnlocks {.volatile.}: uint64 = 0
  irqWaitWhileMasked {.volatile.}: uint64 = 0
  irqWaitInIrq {.volatile.}: uint64 = 0
  irqEoiViolations {.volatile.}: uint64 = 0
  irqDuplicateRegistrations {.volatile.}: uint64 = 0
  irqExceptionRegistrations {.volatile.}: uint64 = 0
  irqNestedIrqEntries {.volatile.}: uint64 = 0
  irqWhileLockedEntries {.volatile.}: uint64 = 0
  irqYieldVectorRegistrations {.volatile.}: uint64 = 0
  irqContextDepthValue {.volatile.}: uint32 = 0
  irqCurrentVectorValue {.volatile.}: int32 = -1

var katanaDfStackTop {.importc: "katana_df_stack_top".}: uint8
var katanaIsrStubTable {.importc: "katana_isr_stub_table".}: array[256, uint64]
var katanaIsrEntryTsc {.importc: "katana_isr_entry_tsc".}: uint64

proc katanaLoadGdt(gdtr: ptr uint8) {.importc: "katana_load_gdt", cdecl.}
proc katanaLoadTss(selector: uint16) {.importc: "katana_load_tss", cdecl.}
proc katanaLoadIdt(idtr: ptr uint8) {.importc: "katana_load_idt", cdecl.}
proc katanaReadCr2(): uint64 {.importc: "katana_read_cr2", cdecl.}
proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc katanaIrqSave(): uint64 {.importc: "katana_irq_save", cdecl.}
proc katanaIrqRestore(flags: uint64)
  {.importc: "katana_irq_restore", cdecl.}
proc katanaReadRflags(): uint64 {.importc: "katana_read_rflags", cdecl.}
proc katanaRdtsc(): uint64 {.importc: "katana_rdtsc", cdecl.}
proc katanaWaitIrq() {.importc: "katana_wait_irq", cdecl.}
proc katanaIdleForever() {.importc: "katana_idle_forever", noreturn.}
proc katanaSyscallSetStack(top: uint64)
  {.importc: "katana_syscall_set_stack", cdecl.}

proc readTsc*(): uint64 {.inline.} =
  katanaRdtsc()

proc irqsEnabled*(): bool {.inline.} =
  (katanaReadRflags() and RflagsInterruptEnable) != 0'u64

proc irqLock*(): IrqGuard =
  ## Nesting-aware interrupt guard. Disables maskable interrupts and restores
  ## the outer saved IF state only when the outermost guard is released.
  let flags = katanaIrqSave()
  if irqDepthValue == 0'u32:
    irqSavedFlagsValue = flags
  irqDepthValue = irqDepthValue + 1'u32
  if irqDepthValue > irqMaxDepthValue:
    irqMaxDepthValue = irqDepthValue
  irqLockCount = irqLockCount + 1'u64
  IrqGuard(active: true, depth: irqDepthValue)

proc irqUnlock*(guard: var IrqGuard) =
  let currentFlags = katanaIrqSave()
  if not guard.active or guard.depth == 0'u32 or
      guard.depth != irqDepthValue:
    irqUnbalancedUnlocks = irqUnbalancedUnlocks + 1'u64
    guard.active = false
    katanaIrqRestore(currentFlags)
    return
  guard.active = false
  irqDepthValue = irqDepthValue - 1'u32
  irqUnlockCount = irqUnlockCount + 1'u64
  if irqDepthValue == 0'u32:
    katanaIrqRestore(irqSavedFlagsValue)
  # While an outer guard remains, interrupts stay disabled.

proc irqAuditSnapshot*(): IrqAudit =
  var guard = irqLock()
  result.depth = irqDepthValue - 1'u32
  result.maxDepth = irqMaxDepthValue
  result.lockCount = irqLockCount
  result.unlockCount = irqUnlockCount
  result.unbalancedUnlocks = irqUnbalancedUnlocks
  result.waitWhileMasked = irqWaitWhileMasked
  result.waitInIrq = irqWaitInIrq
  result.eoiViolations = irqEoiViolations
  result.duplicateRegistrations = irqDuplicateRegistrations
  result.exceptionRegistrations = irqExceptionRegistrations
  result.nestedIrqEntries = irqNestedIrqEntries
  result.irqWhileLockedEntries = irqWhileLockedEntries
  result.yieldVectorRegistrations = irqYieldVectorRegistrations
  irqUnlock(guard)

proc irqRawDepth*(): uint32 {.inline.} =
  ## Scheduler-internal access to the current task's IRQ guard depth.
  irqDepthValue

proc irqRawSavedFlags*(): uint64 {.inline.} =
  irqSavedFlagsValue

proc irqSetRawState*(depth: uint32, flags: uint64) =
  ## Scheduler-internal restore of a parked task's IRQ bookkeeping.
  irqDepthValue = depth
  irqSavedFlagsValue = flags

proc setTrapReturnHook*(hook: TrapReturnHook) =
  trapReturnHook = hook

proc setSyscallHandler*(handler: SyscallHandler) =
  syscallHandler = handler

proc setUserFaultHook*(hook: UserFaultHook) =
  userFaultHook = hook

proc setKernelFaultHook*(hook: KernelFaultHook) =
  kernelFaultHook = hook

proc setTssRsp0*(rsp: uint64) =
  ## Kernel stack top used by the CPU on CPL3 -> CPL0 interrupt entry.
  let p = cast[ptr UncheckedArray[uint8]](addr katanaTss[0])
  for i in 0 ..< 8:
    p[4 + i] = uint8((rsp shr (i * 8)) and 0xFF'u64)
  # The SYSCALL entry stub does not get a hardware stack switch; keep its
  # stack-top slot in lockstep with TSS.rsp0 on every task switch.
  katanaSyscallSetStack(rsp)

proc tssRsp0*(): uint64 =
  let p = cast[ptr UncheckedArray[uint8]](addr katanaTss[0])
  var value = 0'u64
  for i in 0 ..< 8:
    value = value or (uint64(p[4 + i]) shl (i * 8))
  value

proc irqInInterruptContext*(): bool {.inline.} =
  irqContextDepthValue != 0'u32

proc irqOffDepth*(): uint32 {.inline.} =
  irqDepthValue

proc irqCurrentVector*(): int {.inline.} =
  int(irqCurrentVectorValue)

proc irqValidateEoi*(): bool =
  if irqContextDepthValue == 0'u32 or irqCurrentVectorValue < 32'i32 or
      irqCurrentVectorValue == int32(SpuriousVector):
    irqEoiViolations = irqEoiViolations + 1'u64
    return false
  true

proc waitForInterrupt*() =
  ## Enter sti; hlt; cli and return after one interrupt is delivered.
  ## Refuses to run while a guard is held or inside interrupt context, where
  ## enabling interrupts or halting would violate the safety contract.
  if irqDepthValue != 0'u32:
    irqWaitWhileMasked = irqWaitWhileMasked + 1'u64
    return
  if irqContextDepthValue != 0'u32:
    irqWaitInIrq = irqWaitInIrq + 1'u64
    return
  katanaWaitIrq()

proc waitForInterruptUnless*(ready: IrqWaitPredicate,
    ctx: pointer): bool =
  ## Check `ready(ctx)` with maskable interrupts disabled and, if false, run
  ## one `sti; hlt; cli` wait before restoring the caller's interrupt state.
  ## Closing the check/sleep window under `cli` prevents a lost wakeup when the
  ## caller entered with IF set. Returns true only when the pre-wait check was
  ## already ready; callers loop and re-check after a false result.
  if irqDepthValue != 0'u32:
    irqWaitWhileMasked = irqWaitWhileMasked + 1'u64
    return not ready.isNil and ready(ctx)
  if irqContextDepthValue != 0'u32:
    irqWaitInIrq = irqWaitInIrq + 1'u64
    return not ready.isNil and ready(ctx)
  let flags = katanaIrqSave()
  if not ready.isNil and ready(ctx):
    katanaIrqRestore(flags)
    return true
  katanaWaitIrq()
  katanaIrqRestore(flags)
  false

proc idleForever*() {.noreturn.} =
  ## Minimal interrupt-enabled idle loop for paths without timer setup.
  katanaIdleForever()

proc katanaTestBreakpoint(): uint64 {.importc: "katana_test_breakpoint", cdecl.}
proc katanaTestUd2() {.importc: "katana_test_ud2", cdecl.}
proc katanaTestDivideError() {.importc: "katana_test_divide_error", cdecl.}
proc katanaTestGp() {.importc: "katana_test_gp", cdecl.}
proc katanaTestPf() {.importc: "katana_test_pf", cdecl.}

proc store16(p: ptr uint8, off: int, value: uint16) {.inline.} =
  let q = cast[ptr UncheckedArray[uint8]](p)
  q[off] = uint8(value and 0xFF'u16)
  q[off + 1] = uint8((value shr 8) and 0xFF'u16)

proc store64(p: ptr uint8, off: int, value: uint64) {.inline.} =
  let q = cast[ptr UncheckedArray[uint8]](p)
  for i in 0 ..< 8:
    q[off + i] = uint8((value shr (i * 8)) and 0xFF'u64)

proc clearBytes(p: ptr uint8, count: int) {.inline.} =
  let q = cast[ptr UncheckedArray[uint8]](p)
  for i in 0 ..< count:
    q[i] = 0'u8

proc tssDescriptor(base: uint64, limit: uint64): array[2, uint64] =
  ## 16-byte 64-bit available TSS system descriptor (type 0x9, present).
  result[0] =
    (limit and 0xFFFF'u64) or
    ((base and 0xFFFFFF'u64) shl 16) or
    (0x89'u64 shl 40) or
    (((limit shr 16) and 0xF'u64) shl 48) or
    (((base shr 24) and 0xFF'u64) shl 56)
  result[1] = base shr 32

proc setGate(vector: int, handler: uint64, ist: uint64, dpl: int) =
  let gateType =
    if dpl == 3: IdtUserInterruptGate else: IdtInterruptGate
  let lo =
    (handler and 0xFFFF'u64) or
    (uint64(KernelCodeSelector) shl 16) or
    ((ist and 0x7'u64) shl 32) or
    (gateType shl 40) or
    (((handler shr 16) and 0xFFFF'u64) shl 48)
  katanaIdt[vector][0] = lo
  katanaIdt[vector][1] = handler shr 32

proc exceptionsInit*() =
  ## Build and load the kernel GDT/TSS/IDT. Must run with IF clear.
  katanaGdt[0] = 0'u64
  katanaGdt[1] = 0x00AF9A000000FFFF'u64
  katanaGdt[2] = 0x00CF92000000FFFF'u64

  let tssPtr = cast[ptr uint8](addr katanaTss[0])
  clearBytes(tssPtr, TssSize)
  # IST1 is the dedicated Double Fault stack; iomap base = TSS size disables
  # the I/O permission bitmap (offset beyond the TSS limit).
  store64(tssPtr, 36, cast[uint64](addr katanaDfStackTop))
  store16(tssPtr, 102, uint16(TssSize))

  let tssDesc = tssDescriptor(cast[uint64](addr katanaTss[0]), uint64(TssSize - 1))
  katanaGdt[3] = tssDesc[0]
  katanaGdt[4] = tssDesc[1]
  katanaGdt[5] = 0x00CFF2000000FFFF'u64 # user data, DPL 3
  katanaGdt[6] = 0x00AFFA000000FFFF'u64 # user code, 64-bit, DPL 3

  var gdtr: array[10, uint8]
  let gdtrPtr = cast[ptr uint8](addr gdtr[0])
  store16(gdtrPtr, 0, uint16(sizeof(katanaGdt) - 1))
  store64(gdtrPtr, 2, cast[uint64](addr katanaGdt[0]))

  katanaLoadGdt(gdtrPtr)
  katanaLoadTss(TssSelector)

  clearBytes(cast[ptr uint8](addr katanaIdt[0]), sizeof(katanaIdt))
  for vector in 0 ..< 256:
    let ist = if vector == 8: DfIstIndex else: 0'u64
    let dpl = if vector == int(SyscallVector): 3 else: 0
    setGate(vector, katanaIsrStubTable[vector], ist, dpl)

  var idtr: array[10, uint8]
  let idtrPtr = cast[ptr uint8](addr idtr[0])
  store16(idtrPtr, 0, uint16(sizeof(katanaIdt) - 1))
  store64(idtrPtr, 2, cast[uint64](addr katanaIdt[0]))

  katanaLoadIdt(idtrPtr)

proc writeDec*(value: uint32) =
  if value >= 10'u32:
    writeDec(value div 10'u32)
  let digit = uint8(ord('0')) + uint8(value mod 10'u32)
  discard serial.writeByte(digit)

proc writeHex64*(value: uint64) =
  discard serial.writeString("0x")
  var shift = 60
  while shift >= 0:
    let nibble = (value shr shift) and 0xF'u64
    let digit =
      if nibble < 10'u64:
        uint8(ord('0')) + uint8(nibble)
      else:
        uint8(ord('a')) + uint8(nibble - 10'u64)
    discard serial.writeByte(digit)
    shift -= 4

proc registerIrqHandler*(vector: int, handler: IrqHandler): bool =
  ## Register a handler for an external vector (32-255). Refuses exception or
  ## out-of-range vectors, nil handlers, and duplicate claims.
  if vector < 0 or vector > 255 or handler.isNil:
    return false
  if vector < 32:
    irqExceptionRegistrations = irqExceptionRegistrations + 1'u64
    return false
  if vector == int(YieldVector):
    irqYieldVectorRegistrations = irqYieldVectorRegistrations + 1'u64
    return false
  if vector == int(SyscallVector):
    return false
  if not irqHandlers[vector].isNil:
    irqDuplicateRegistrations = irqDuplicateRegistrations + 1'u64
    return false
  irqHandlers[vector] = handler
  true

proc unregisterIrqHandler*(vector: int): bool =
  ## Release a previously registered external vector handler. Higher layers
  ## must quiesce the interrupt source before calling this.
  if vector < 32 or vector > 255 or irqHandlers[vector].isNil:
    return false
  irqHandlers[vector] = nil
  true

proc irqEntryTsc*(): uint64 {.inline.} =
  ## Timestamp captured at ISR entry before register saves.
  katanaIsrEntryTsc

proc idtGatePresent*(vector: int): bool =
  if vector < 0 or vector > 255:
    return false
  katanaIdt[vector][0] != 0'u64 or katanaIdt[vector][1] != 0'u64

proc idtGateDpl*(vector: int): int =
  if vector < 0 or vector > 255:
    return -1
  int((katanaIdt[vector][0] shr 45) and 3'u64)

proc finishDispatch(frame: ptr ExceptionFrame, vector: int, entryTsc: uint64,
    previousContext: uint32, previousVector: int32): ptr ExceptionFrame =
  if vector >= 32 and vector != int(YieldVector) and
      vector != int(SyscallVector):
    telemetryRecord(vector, entryTsc, readTsc())
  irqCurrentVectorValue = previousVector
  irqContextDepthValue = previousContext
  if trapReturnHook.isNil:
    return frame
  trapReturnHook(frame, vector)

proc katanaExceptionDispatch(frame: ptr ExceptionFrame): ptr ExceptionFrame
    {.exportc: "katanaExceptionDispatch", cdecl.} =
  let entryTsc = katanaIsrEntryTsc
  let vector = int(frame.vector)
  let previousContext = irqContextDepthValue
  let previousVector = irqCurrentVectorValue
  if vector >= 32 and vector != int(YieldVector) and
      vector != int(SyscallVector):
    if previousContext != 0'u32:
      irqNestedIrqEntries = irqNestedIrqEntries + 1'u64
    if irqDepthValue != 0'u32:
      irqWhileLockedEntries = irqWhileLockedEntries + 1'u64
  irqContextDepthValue = irqContextDepthValue + 1'u32
  irqCurrentVectorValue = int32(vector)

  if vector == int(YieldVector):
    # Software yield trap: no handler, no APIC EOI, no telemetry sample.
    return finishDispatch(frame, vector, entryTsc,
      previousContext, previousVector)

  if vector == int(SyscallVector):
    if syscallHandler.isNil:
      discard serial.writeString("KATANA: SYSCALL UNHANDLED\n")
      katanaHalt()
    syscallHandler(frame)
    return finishDispatch(frame, vector, entryTsc,
      previousContext, previousVector)

  if vector >= 32:
    let handler = irqHandlers[vector]
    if handler.isNil:
      discard serial.writeString("KATANA: IRQ ")
      writeDec(uint32(vector))
      discard serial.writeString(" UNHANDLED\n")
      katanaHalt()
    handler(frame)
    return finishDispatch(frame, vector, entryTsc,
      previousContext, previousVector)

  if (frame.cs and 3'u64) == 3'u64:
    # Ring-3 exception: contain it to the offending task instead of halting
    # the kernel. Fail closed if no hook is installed.
    if not userFaultHook.isNil:
      userFaultHook(frame, vector)
      return finishDispatch(frame, vector, entryTsc,
        previousContext, previousVector)
    discard serial.writeString("KATANA: USER EXC ")
    writeDec(uint32(vector))
    discard serial.writeString(" UNHANDLED\n")
    katanaHalt()

  if not kernelFaultHook.isNil and kernelFaultHook(frame, vector):
    return finishDispatch(frame, vector, entryTsc,
      previousContext, previousVector)

  discard serial.writeString("KATANA: EXC ")
  writeDec(uint32(vector))
  discard serial.writeByte(uint8(ord(' ')))
  writeHex64(frame.errorCode)
  if vector == 14:
    discard serial.writeString(" cr2=")
    writeHex64(katanaReadCr2())
  discard serial.writeString("\n")

  if vector == 3:
    # #BP is a trap: return through iretq.
    return finishDispatch(frame, vector, entryTsc,
      previousContext, previousVector)
  katanaHalt()

proc runExceptionTest*(which: int) =
  case which
  of 0:
    katanaTestDivideError()
  of 3:
    let preserved = katanaTestBreakpoint()
    if preserved == 1'u64:
      discard serial.writeString("KATANA: EXC OK\n")
    else:
      discard serial.writeString("KATANA: EXC REG FAIL\n")
      katanaHalt()
  of 6:
    katanaTestUd2()
  of 8:
    # Remove the #GP gate and the vector-0x80 gate used by katanaTestGp (all
    # external vectors now have gates), then trigger #GP: delivering it raises
    # #DF, which runs on IST1.
    katanaIdt[13][0] = 0'u64
    katanaIdt[13][1] = 0'u64
    katanaIdt[0x80][0] = 0'u64
    katanaIdt[0x80][1] = 0'u64
    katanaTestGp()
  of 13:
    # Clear the vector-0x80 gate so int 0x80 raises #GP with error code 0x402.
    katanaIdt[0x80][0] = 0'u64
    katanaIdt[0x80][1] = 0'u64
    katanaTestGp()
  of 14:
    katanaTestPf()
  else:
    discard serial.writeString("KATANA: EXC TEST BAD VECTOR\n")
    katanaHalt()

proc excTestVector*(): int =
  when KatanaExcTest >= 0:
    result = KatanaExcTest
  else:
    result = -1
