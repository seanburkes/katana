## Kernel-owned GDT, TSS, IDT, CPU exception dispatch, and external-vector
## handler dispatch.
##
## The descriptor tables live in kernel .bss (or .data/.rodata for the stub
## table in src/boot/isr.S).  Vectors 0-31 route CPU exceptions; vectors
## 32-255 route external interrupts to registered handlers.  Interrupt gates
## clear IF on entry, so handlers run with maskable interrupts disabled.

import ./serial

const
  KernelCodeSelector* = 0x08'u16
  KernelDataSelector* = 0x10'u16
  TssSelector* = 0x18'u16

  TssSize = 104
  DfIstIndex = 1'u64

  IdtInterruptGate = 0x8E'u64

  TimerVector* = 0x20'u8
  SelfIpiVector* = 0x21'u8
  SpuriousVector* = 0xFF'u8

  KatanaExcTest {.intdefine.} = -1

type
  ExceptionFrame* = object
    r15, r14, r13, r12, r11, r10, r9, r8: uint64
    rbp, rdi, rsi, rdx, rcx, rbx, rax: uint64
    vector*: uint64
    errorCode*: uint64
    rip*: uint64
    cs*: uint64
    rflags*: uint64

  IrqHandler* = proc(frame: ptr ExceptionFrame) {.nimcall.}

static:
  doAssert sizeof(ExceptionFrame) == 160

var
  katanaGdt {.align: 16.}: array[5, uint64]
  katanaTss {.align: 16.}: array[TssSize, uint8]
  katanaIdt {.align: 16.}: array[256, array[2, uint64]]
  irqHandlers: array[256, IrqHandler]

var katanaDfStackTop {.importc: "katana_df_stack_top".}: uint8
var katanaIsrStubTable {.importc: "katana_isr_stub_table".}: array[256, uint64]

proc katanaLoadGdt(gdtr: ptr uint8) {.importc: "katana_load_gdt", cdecl.}
proc katanaLoadTss(selector: uint16) {.importc: "katana_load_tss", cdecl.}
proc katanaLoadIdt(idtr: ptr uint8) {.importc: "katana_load_idt", cdecl.}
proc katanaReadCr2(): uint64 {.importc: "katana_read_cr2", cdecl.}
proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc katanaCli() {.importc: "katana_cli", cdecl.}
proc katanaSti() {.importc: "katana_sti", cdecl.}
proc katanaIrqSave(): uint64 {.importc: "katana_irq_save", cdecl.}
proc katanaIrqRestore(flags: uint64)
  {.importc: "katana_irq_restore", cdecl.}
proc katanaWaitIrq() {.importc: "katana_wait_irq", cdecl.}
proc katanaIdleForever() {.importc: "katana_idle_forever", noreturn.}

proc irqDisable*() {.inline.} =
  katanaCli()

proc irqEnable*() {.inline.} =
  katanaSti()

proc irqSave*(): uint64 {.inline.} =
  katanaIrqSave()

proc irqRestore*(flags: uint64) {.inline.} =
  katanaIrqRestore(flags)

proc waitForInterrupt*() {.inline.} =
  ## Enter sti; hlt; cli and return after one interrupt is delivered.
  katanaWaitIrq()

proc idleForever*() {.noreturn.} =
  ## Normal kernel idle loop: enable interrupts and halt between them.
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

proc setGate(vector: int, handler: uint64, ist: uint64) =
  let lo =
    (handler and 0xFFFF'u64) or
    (uint64(KernelCodeSelector) shl 16) or
    ((ist and 0x7'u64) shl 32) or
    (IdtInterruptGate shl 40) or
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

  var gdtr: array[10, uint8]
  let gdtrPtr = cast[ptr uint8](addr gdtr[0])
  store16(gdtrPtr, 0, uint16(sizeof(katanaGdt) - 1))
  store64(gdtrPtr, 2, cast[uint64](addr katanaGdt[0]))

  katanaLoadGdt(gdtrPtr)
  katanaLoadTss(TssSelector)

  clearBytes(cast[ptr uint8](addr katanaIdt[0]), sizeof(katanaIdt))
  for vector in 0 ..< 256:
    let ist = if vector == 8: DfIstIndex else: 0'u64
    setGate(vector, katanaIsrStubTable[vector], ist)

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
  ## Register a handler for an external vector (32-255). Returns false for
  ## exception vectors or out-of-range vectors.
  if vector < 32 or vector > 255:
    return false
  irqHandlers[vector] = handler
  true

proc idtGatePresent*(vector: int): bool =
  if vector < 0 or vector > 255:
    return false
  katanaIdt[vector][0] != 0'u64 or katanaIdt[vector][1] != 0'u64

proc katanaExceptionDispatch(frame: ptr ExceptionFrame)
    {.exportc: "katanaExceptionDispatch", cdecl.} =
  let vector = int(frame.vector)
  if vector >= 32:
    let handler = irqHandlers[vector]
    if handler.isNil:
      discard serial.writeString("KATANA: IRQ ")
      writeDec(uint32(vector))
      discard serial.writeString(" UNHANDLED\n")
      katanaHalt()
    handler(frame)
    return

  discard serial.writeString("KATANA: EXC ")
  writeDec(uint32(vector))
  discard serial.writeByte(uint8(ord(' ')))
  writeHex64(frame.errorCode)
  if vector == 14:
    discard serial.writeString(" cr2=")
    writeHex64(katanaReadCr2())
  discard serial.writeString("\n")

  if vector == 3:
    return                    # #BP is a trap: return through iretq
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
