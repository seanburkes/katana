## Per-task x87/SSE state support built on FXSAVE/FXRSTOR.
##
## Kernel code is compiled with -mgeneral-regs-only and never touches x87/SSE
## registers itself. Each task owns a 16-byte-aligned 512-byte FXSAVE image;
## the assembly helpers only name memory operands on those images. XSAVE/AVX
## are deferred because the pinned qemu64 CPU model exposes FXSR/SSE/SSE2 only.

const
  FpuStateSize* = 512
  FpuStateAlign* = 16

  Cr0Mp = 1'u64 shl 1
  Cr0Em = 1'u64 shl 2
  Cr0Ts = 1'u64 shl 3
  Cr4Osfxsr = 1'u64 shl 9
  Cr4Osxmmexcpt = 1'u64 shl 10
  CpuidEdxFxsr = 1'u64 shl 24
  CpuidEdxSse = 1'u64 shl 25
  CpuidEdxSse2 = 1'u64 shl 26
  FeatureMask = CpuidEdxFxsr or CpuidEdxSse or CpuidEdxSse2

type
  FpuError* = enum
    fpuOk,
    fpuNoFxsr,
    fpuNoSse,
    fpuNoSse2

var
  fpuReady = false
  fpuDefaultState {.align: 16.}: array[FpuStateSize, uint8]

proc readCr0(): uint64 {.importc: "katana_read_cr0", cdecl.}
proc writeCr0(value: uint64) {.importc: "katana_write_cr0", cdecl.}
proc readCr4(): uint64 {.importc: "katana_read_cr4", cdecl.}
proc writeCr4(value: uint64) {.importc: "katana_write_cr4", cdecl.}
proc cpuidLeaf1Edx(): uint64 {.importc: "katana_cpuid_leaf1_edx", cdecl.}
proc fpuSaveAsm(dst: pointer) {.importc: "katana_fpu_save", cdecl.}
proc fpuRestoreAsm(src: pointer) {.importc: "katana_fpu_restore", cdecl.}

proc buildDefaultState() =
  for i in 0 ..< FpuStateSize:
    fpuDefaultState[i] = 0'u8
  # FCW = 0x037F, MXCSR = 0x1F80, MXCSR_MASK = 0xFFFF; FSW/FTW/x87 data and
  # all XMM registers are zero, matching fninit + default MXCSR + fxsave.
  fpuDefaultState[0] = 0x7F'u8
  fpuDefaultState[1] = 0x03'u8
  fpuDefaultState[24] = 0x80'u8
  fpuDefaultState[25] = 0x1F'u8
  fpuDefaultState[28] = 0xFF'u8
  fpuDefaultState[29] = 0xFF'u8

proc fpuInit*(): FpuError =
  if fpuReady:
    return fpuOk
  let features = cpuidLeaf1Edx()
  if (features and CpuidEdxFxsr) == 0'u64:
    return fpuNoFxsr
  if (features and CpuidEdxSse) == 0'u64:
    return fpuNoSse
  if (features and CpuidEdxSse2) == 0'u64:
    return fpuNoSse2
  writeCr4(readCr4() or Cr4Osfxsr or Cr4Osxmmexcpt)
  var cr0 = readCr0()
  cr0 = (cr0 or Cr0Mp) and not (Cr0Em or Cr0Ts)
  writeCr0(cr0)
  buildDefaultState()
  fpuReady = true
  fpuOk

proc fpuInitialized*(): bool {.inline.} =
  fpuReady

proc fpuPolicyOk*(): bool =
  let features = cpuidLeaf1Edx()
  let cr0 = readCr0()
  let cr4 = readCr4()
  (features and FeatureMask) == FeatureMask and
    (cr0 and (Cr0Em or Cr0Ts)) == 0'u64 and
    (cr0 and Cr0Mp) != 0'u64 and
    (cr4 and (Cr4Osfxsr or Cr4Osxmmexcpt)) ==
      (Cr4Osfxsr or Cr4Osxmmexcpt)

proc fpuCopyDefault*(dst: pointer) =
  if dst.isNil:
    return
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for i in 0 ..< FpuStateSize:
    d[i] = fpuDefaultState[i]

proc fpuSave*(dst: pointer) {.inline.} =
  if not dst.isNil:
    fpuSaveAsm(dst)

proc fpuRestore*(src: pointer) {.inline.} =
  if not src.isNil:
    fpuRestoreAsm(src)
