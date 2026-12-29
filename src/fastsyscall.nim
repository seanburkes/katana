## Fast ring-3 -> kernel transitions with SYSCALL/SYSRET.
##
## `fastSyscallInit` checks CPUID extended leaf 0x80000001 for SYSCALL/SYSRET,
## sets IA32_EFER.SCE, programs IA32_STAR with the kernel/user selector bases,
## points IA32_LSTAR at the assembly entry stub, and programs IA32_FMASK to
## clear TF/IF/DF/IOPL/NT/AC on entry. The legacy DPL-3 int 0x80 gate remains
## available and shares the same dispatcher and normalized ExceptionFrame
## layout. Built-in assembly payloads stay on int 0x80 for compatibility
## coverage; C fixtures use the SYSCALL instruction.

import ./exceptions

const
  EferMsr = 0xC0000080'u32
  StarMsr = 0xC0000081'u32
  LstarMsr = 0xC0000082'u32
  FmaskMsr = 0xC0000084'u32

  EferSce = 1'u64
  # STAR[47:32] = kernel CS (SS = CS + 8), STAR[63:48] = user base where
  # SYSRET loads CS = base + 16 | 3 and SS = base + 8 | 3.
  KernelStarBase = 0x08'u64
  UserStarBase = 0x20'u64
  StarExpected = (UserStarBase shl 48) or (KernelStarBase shl 32)

  # Clear TF (8), IF (9), DF (10), IOPL (12-13), NT (14), and AC (18).
  FmaskValue = 0x47700'u64

  CpuidSyscallBit = 1'u32 shl 11
  CpuidExtLeaf = 0x80000001'u32

  # Mirrored in src/boot/fastsyscall.S and src/boot/isr.S. Tags frames built
  # by SYSCALL so the shared trap-return router selects sysretq instead of
  # iretq; int 0x80 and fault frames carry 0 (or a real error code).
  FastSyscallMarker* = 0x4B4154414E414653'u64

type
  FastSyscallError* = enum
    fscOk,
    fscNoSyscall

var
  fastSyscallReady = false

proc readMsr(msr: uint32): uint64 {.importc: "katana_read_msr", cdecl.}
proc writeMsr(msr: uint32, value: uint64)
  {.importc: "katana_write_msr", cdecl.}
proc cpuidExtMax(): uint32 {.importc: "katana_cpuid_ext_max", cdecl.}
proc cpuidExtEdx(): uint32 {.importc: "katana_cpuid_ext_edx", cdecl.}
var katanaSyscallEntrySym {.importc: "katana_syscall_entry".}: uint8
proc syscallSetStack(top: uint64)
  {.importc: "katana_syscall_set_stack", cdecl.}
proc readSysretCount(): uint64
  {.importc: "katana_read_sysret_count", cdecl.}

static:
  doAssert uint64(KernelCodeSelector) == KernelStarBase
  doAssert uint64(UserCodeSelector) == UserStarBase + 16'u64
  doAssert uint64(UserDataSelector) == UserStarBase + 8'u64

proc fastSyscallEntryAddress*(): uint64 {.inline.} =
  cast[uint64](addr katanaSyscallEntrySym)

proc fastSyscallSetStackTop*(top: uint64) {.inline.} =
  ## Point the SYSCALL entry stub at the current task's kernel stack top.
  ## Called from setTssRsp0 on every task switch together with TSS.rsp0.
  syscallSetStack(top)

proc fastSyscallInit*(): FastSyscallError =
  if fastSyscallReady:
    return fscOk
  if cpuidExtMax() < CpuidExtLeaf or
      (cpuidExtEdx() and CpuidSyscallBit) == 0'u32:
    return fscNoSyscall
  writeMsr(EferMsr, readMsr(EferMsr) or EferSce)
  writeMsr(StarMsr, StarExpected)
  writeMsr(LstarMsr, fastSyscallEntryAddress())
  writeMsr(FmaskMsr, FmaskValue)
  fastSyscallReady = true
  fscOk

proc fastSyscallInitialized*(): bool {.inline.} =
  fastSyscallReady

proc fastSyscallPolicyOk*(): bool =
  ## Verify the hardware MSR state matches the programmed fast-call contract.
  if not fastSyscallReady:
    return false
  (readMsr(EferMsr) and EferSce) != 0'u64 and
    readMsr(StarMsr) == StarExpected and
    readMsr(LstarMsr) == fastSyscallEntryAddress() and
    readMsr(FmaskMsr) == FmaskValue

proc fastSyscallFmask*(): uint64 {.inline.} =
  FmaskValue

proc fastSysretCount*(): uint64 {.inline.} =
  ## Number of marked syscall frames returned through sysretq.
  readSysretCount()
