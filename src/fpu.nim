## Per-task x87/SSE/AVX state support built on XSAVE/XRSTOR with an FXSAVE
## fallback for the default qemu64 baseline.
##
## Kernel code is compiled with -mgeneral-regs-only and never touches x87/SSE/
## AVX registers itself. Each task owns a 64-byte-aligned state buffer large
## enough for the bounded XSAVE area; the assembly helpers only name memory
## operands on those images.

const
  FpuStateSize* = 4096
  FpuStateAlign* = 64
  FpuLegacySize = 512'u64
  FpuXsaveMinSize = 576'u64
  FpuXsaveHeaderOffset = 512

  Cr0Mp = 1'u64 shl 1
  Cr0Em = 1'u64 shl 2
  Cr0Ts = 1'u64 shl 3
  Cr4Osfxsr = 1'u64 shl 9
  Cr4Osxmmexcpt = 1'u64 shl 10
  Cr4Osxsave = 1'u64 shl 18
  CpuidEdxFxsr = 1'u64 shl 24
  CpuidEdxSse = 1'u64 shl 25
  CpuidEdxSse2 = 1'u64 shl 26
  CpuidEcxXsave = 1'u64 shl 26
  CpuidEcxAvx = 1'u64 shl 28
  Xcr0X87SseAvx = 0x7'u64
  FeatureMask = CpuidEdxFxsr or CpuidEdxSse or CpuidEdxSse2

type
  FpuError* = enum
    fpuOk,
    fpuNoFxsr,
    fpuNoSse,
    fpuNoSse2,
    fpuBadXsave

  FpuMode* = enum
    fmFxsave,
    fmXsave

var
  fpuReady = false
  modeValue = fmFxsave
  activeStateSizeValue = FpuLegacySize
  fpuDefaultState {.align: FpuStateAlign.}: array[FpuStateSize, uint8]

proc readCr0(): uint64 {.importc: "katana_read_cr0", cdecl.}
proc writeCr0(value: uint64) {.importc: "katana_write_cr0", cdecl.}
proc readCr4(): uint64 {.importc: "katana_read_cr4", cdecl.}
proc writeCr4(value: uint64) {.importc: "katana_write_cr4", cdecl.}
proc cpuidLeaf1Edx(): uint64 {.importc: "katana_cpuid_leaf1_edx", cdecl.}
proc cpuidLeaf1Ecx(): uint64 {.importc: "katana_cpuid_leaf1_ecx", cdecl.}
proc cpuidMaxLeaf(): uint32 {.importc: "katana_cpuid_max_leaf", cdecl.}
proc cpuidLeaf0dEax(subleaf: uint32): uint32
  {.importc: "katana_cpuid_leaf0d_eax", cdecl.}
proc cpuidLeaf0dEbx(subleaf: uint32): uint32
  {.importc: "katana_cpuid_leaf0d_ebx", cdecl.}
proc readXcr0(): uint64 {.importc: "katana_read_xcr0", cdecl.}
proc writeXcr0(value: uint64) {.importc: "katana_write_xcr0", cdecl.}
proc fpuSaveAsm(dst: pointer) {.importc: "katana_fpu_save", cdecl.}
proc fpuRestoreAsm(src: pointer) {.importc: "katana_fpu_restore", cdecl.}
proc fpuSaveXsaveAsm(dst: pointer)
  {.importc: "katana_fpu_save_xsave", cdecl.}
proc fpuRestoreXsaveAsm(src: pointer)
  {.importc: "katana_fpu_restore_xsave", cdecl.}

proc buildDefaultState() =
  for i in 0 ..< FpuStateSize:
    fpuDefaultState[i] = 0'u8
  # FCW = 0x037F, MXCSR = 0x1F80, MXCSR_MASK = 0xFFFF; FSW/FTW/x87 data and
  # all XMM/YMM registers are zero, matching fninit + default MXCSR + xsave.
  fpuDefaultState[0] = 0x7F'u8
  fpuDefaultState[1] = 0x03'u8
  fpuDefaultState[24] = 0x80'u8
  fpuDefaultState[25] = 0x1F'u8
  fpuDefaultState[28] = 0xFF'u8
  fpuDefaultState[29] = 0xFF'u8
  if modeValue == fmXsave:
    # XSTATE_BV at the XSAVE header names x87/SSE/AVX; the YMM region is zero.
    fpuDefaultState[FpuXsaveHeaderOffset] = 0x07'u8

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
  let featuresEcx = cpuidLeaf1Ecx()
  let wantsXsave = (featuresEcx and CpuidEcxXsave) != 0'u64 and
    (featuresEcx and CpuidEcxAvx) != 0'u64
  var cr4 = readCr4() or Cr4Osfxsr or Cr4Osxmmexcpt
  if wantsXsave:
    if cpuidMaxLeaf() < 0xDu32:
      return fpuBadXsave
    cr4 = cr4 or Cr4Osxsave
  writeCr4(cr4)
  var cr0 = readCr0()
  cr0 = (cr0 or Cr0Mp) and not (Cr0Em or Cr0Ts)
  writeCr0(cr0)
  if wantsXsave:
    writeXcr0(Xcr0X87SseAvx)
    if readXcr0() != Xcr0X87SseAvx:
      return fpuBadXsave
    let supported = uint64(cpuidLeaf0dEax(0'u32))
    if (supported and Xcr0X87SseAvx) != Xcr0X87SseAvx:
      return fpuBadXsave
    let size = uint64(cpuidLeaf0dEbx(0'u32))
    if size < FpuXsaveMinSize or size > uint64(FpuStateSize):
      return fpuBadXsave
    activeStateSizeValue = size
    modeValue = fmXsave
  else:
    activeStateSizeValue = FpuLegacySize
    modeValue = fmFxsave
  buildDefaultState()
  fpuReady = true
  fpuOk

proc fpuInitialized*(): bool {.inline.} =
  fpuReady

proc fpuMode*(): FpuMode {.inline.} =
  modeValue

proc fpuStateBytes*(): uint64 {.inline.} =
  activeStateSizeValue

proc fpuPolicyOk*(): bool =
  let features = cpuidLeaf1Edx()
  let cr0 = readCr0()
  let cr4 = readCr4()
  if (features and FeatureMask) != FeatureMask or
      (cr0 and (Cr0Em or Cr0Ts)) != 0'u64 or
      (cr0 and Cr0Mp) == 0'u64 or
      (cr4 and (Cr4Osfxsr or Cr4Osxmmexcpt)) !=
        (Cr4Osfxsr or Cr4Osxmmexcpt):
    return false
  if modeValue == fmXsave:
    if (cr4 and Cr4Osxsave) == 0'u64:
      return false
    if readXcr0() != Xcr0X87SseAvx:
      return false
    let size = uint64(cpuidLeaf0dEbx(0'u32))
    if size < FpuXsaveMinSize or size > uint64(FpuStateSize) or
        size != activeStateSizeValue:
      return false
  true

proc fpuCopyDefault*(dst: pointer) =
  if dst.isNil:
    return
  let d = cast[ptr UncheckedArray[uint8]](dst)
  for i in 0 ..< FpuStateSize:
    d[i] = fpuDefaultState[i]

proc fpuSave*(dst: pointer) {.inline.} =
  if dst.isNil:
    return
  if modeValue == fmXsave:
    fpuSaveXsaveAsm(dst)
  else:
    fpuSaveAsm(dst)

proc fpuRestore*(src: pointer) {.inline.} =
  if src.isNil:
    return
  if modeValue == fmXsave:
    fpuRestoreXsaveAsm(src)
  else:
    fpuRestoreAsm(src)
