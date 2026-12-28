## Four-level x86-64 page-table manager and paging bring-up.
##
## Leaf mappings use 4 KiB pages only. Page-table pages are allocated as zeroed
## physical frames and accessed through the HHDM. Intermediate entries always
## carry Present|Writable with User and NX clear; leaf entries carry the exact
## requested permissions and cache policy.

import ./address
import ./memory
import ./serial
import ./va

const
  PageTableEntries = 512
  PageTableSize = PageSize

  FlagPresent* = 1'u64 shl 0
  FlagWritable* = 1'u64 shl 1
  FlagUser* = 1'u64 shl 2
  FlagPwt* = 1'u64 shl 3
  FlagPcd* = 1'u64 shl 4
  FlagAccessed* = 1'u64 shl 5
  FlagDirty* = 1'u64 shl 6
  FlagPat* = 1'u64 shl 7
  FlagHuge* = 1'u64 shl 7 # PDE bit 7; 4 KiB PTE bit 7 is PAT.
  FlagGlobal* = 1'u64 shl 8
  FlagCow* = 1'u64 shl 9 # software bit: shared writable page, break on write
  FlagNx* = 1'u64 shl 63

  PhysAddrMask* = 0x000FFFFFFFFF000'u64
  LeafFlagMask = FlagPresent or FlagWritable or FlagUser or FlagPwt or
    FlagPcd or FlagPat or FlagNx

  MsrPat = 0x277'u32
  CpuidPatBit = 1'u32 shl 16

  PatUc = 0x00'u8
  PatWc = 0x01'u8
  PatWt = 0x04'u8
  PatWp = 0x05'u8
  PatWb = 0x06'u8
  PatUcMinus = 0x07'u8

  Cr0Wp = 1'u64 shl 16
  Cr0Pg = 1'u64 shl 31
  Cr4Pae = 1'u64 shl 5
  Cr4La57 = 1'u64 shl 12
  EferNxe = 1'u64 shl 11

  MaxU64 = 0xFFFFFFFFFFFFFFFF'u64

  TestNonCanonicalVa* = 0x0000800000000000'u64

  # User address space occupies PML4 index 1. Kernel mappings stay in PML4
  # index 0 (kernel VA arena) and the higher half (indices 256..511); address
  # space roots copy those entries and own only this subtree.
  UserPml4Index* = 1
  UserAddressSpaceBase* = 0x0000008000000000'u64
  UserAddressSpaceSize* = 0x0000008000000000'u64 # 512 GiB
  UserAddressSpaceLimit* = UserAddressSpaceBase + UserAddressSpaceSize

  KatanaPagingTest {.intdefine.} = -1

type
  AddressSpace* = object
    rootPhys*: uint64

  CachePolicy* = enum
    cpWriteBack
    cpUncacheable
    cpWriteCombining

  PagePerms* = object
    writable*: bool
    executable*: bool
    user*: bool
    cache*: CachePolicy

  PagingError* = enum
    pgOk,
    pgNotInitialized,
    pgAlreadyInitialized,
    pgUnaligned,
    pgNonCanonical,
    pgInvalidFlags,
    pgUserUnsupported,
    pgAlreadyMapped,
    pgNotMapped,
    pgOutOfMemory,
    pgBadPhysical,
    pgUsableRam,
    pgInvalidSize,
    pgFiveLevel,
    pgNoPae,
    pgPagingDisabled,
    pgNoNxe,
    pgNoWriteProtect,
    pgNoPat,
    pgBadPat,
    pgCr3Switch,
    pgInvalidAddressSpace,
    pgAddressSpaceActive,
    pgUserAddressRange

  CowFaultResult* = enum
    crOk,
    crNotCow,
    crOutOfMemory,
    crBadPage

  CowAudit* = object
    breaks*: uint64
    failures*: uint64

  PageTable = array[PageTableEntries, uint64]

var
  cowBreakCountValue {.volatile.}: uint64 = 0
  cowFailureCountValue {.volatile.}: uint64 = 0
  requestsStartSymbol {.importc: "__limine_requests_start".}: uint8
  requestsEndSymbol {.importc: "__limine_requests_end".}: uint8
  textStartSymbol {.importc: "__text_start".}: uint8
  textEndSymbol {.importc: "__text_end".}: uint8
  rodataStartSymbol {.importc: "__rodata_start".}: uint8
  rodataEndSymbol {.importc: "__rodata_end".}: uint8
  dataStartSymbol {.importc: "__data_start".}: uint8
  dataEndSymbol {.importc: "__data_end".}: uint8

var
  rootPhysValue = 0'u64
  pagingReady = false

proc katanaHalt() {.importc: "katana_halt", noreturn.}
proc readCr0(): uint64 {.importc: "katana_read_cr0", cdecl.}
proc writeCr0(value: uint64) {.importc: "katana_write_cr0", cdecl.}
proc readCr3(): uint64 {.importc: "katana_read_cr3", cdecl.}
proc writeCr3(value: uint64) {.importc: "katana_write_cr3", cdecl.}
proc readCr4(): uint64 {.importc: "katana_read_cr4", cdecl.}
proc readEfer(): uint64 {.importc: "katana_read_efer", cdecl.}
proc writeEfer(value: uint64) {.importc: "katana_write_efer", cdecl.}
proc invlpg(virtualAddress: uint64) {.importc: "katana_invlpg", cdecl.}
proc testReadU64(address: uint64): uint64
  {.importc: "katana_test_read_u64", cdecl.}
proc testWriteU64(address: uint64)
  {.importc: "katana_test_write_u64", cdecl.}
proc testCallAddr(address: uint64)
  {.importc: "katana_test_call_addr", cdecl.}
proc cpuidLeaf1Edx(): uint32 {.importc: "katana_cpuid_leaf1_edx", cdecl.}
proc readMsr(msr: uint32): uint64 {.importc: "katana_read_msr", cdecl.}

proc patEntry*(patValue: uint64, index: int): uint8 =
  if index < 0 or index >= 8:
    return 0'u8
  uint8((patValue shr (index * 8)) and 0xFF'u64)

proc patLayoutMatchesLimine*(patValue: uint64): bool =
  ## Limine's x86-64 boot protocol fixes this PAT layout for the kernel:
  ## PAT0=WB, PAT1=WT, PAT2=UC-, PAT3=UC, PAT4=WP, PAT5=WC, PAT6=UC, PAT7=UC.
  patEntry(patValue, 0) == PatWb and
    patEntry(patValue, 1) == PatWt and
    patEntry(patValue, 2) == PatUcMinus and
    patEntry(patValue, 3) == PatUc and
    patEntry(patValue, 4) == PatWp and
    patEntry(patValue, 5) == PatWc and
    patEntry(patValue, 6) == PatUc and
    patEntry(patValue, 7) == PatUc

proc pml4Index(va: uint64): int {.inline.} =
  int((va shr 39) and 0x1FF'u64)

proc pdptIndex(va: uint64): int {.inline.} =
  int((va shr 30) and 0x1FF'u64)

proc pdIndex(va: uint64): int {.inline.} =
  int((va shr 21) and 0x1FF'u64)

proc ptIndex(va: uint64): int {.inline.} =
  int((va shr 12) and 0x1FF'u64)

proc tableAt(phys: uint64): ptr PageTable =
  var virt: uint64
  if not physToVirt(phys, PageTableSize, virt):
    return nil
  cast[ptr PageTable](virt)

proc validatePerms(perms: PagePerms, allowUser: bool): PagingError =
  if perms.writable and perms.executable:
    return pgInvalidFlags
  if perms.user and not allowUser:
    return pgUserUnsupported
  case perms.cache
  of cpWriteBack, cpUncacheable, cpWriteCombining:
    discard
  pgOk

proc leafCacheFlags*(cache: CachePolicy): uint64 =
  case cache
  of cpWriteBack:
    0'u64
  of cpUncacheable:
    # PCD=1, PWT=0, PAT=0 selects PAT2 (UC-) under the Limine PAT layout.
    FlagPcd
  of cpWriteCombining:
    # PCD=0, PWT=1, PAT=1 selects PAT5 (WC) under the Limine PAT layout.
    FlagPat or FlagPwt

proc leafFlags(perms: PagePerms): uint64 =
  result = FlagPresent
  if perms.writable:
    result = result or FlagWritable
  if perms.user:
    result = result or FlagUser
  if not perms.executable:
    result = result or FlagNx
  result = result or leafCacheFlags(perms.cache)

proc currentPatValue*(): uint64 =
  readMsr(MsrPat)

proc validateAddress(va, pa: uint64, checkPhysical: bool): PagingError =
  if not isPageAligned(va):
    return pgUnaligned
  if not isCanonical(va):
    return pgNonCanonical
  if checkPhysical:
    if not isPageAligned(pa):
      return pgUnaligned
    if (pa and not PhysAddrMask) != 0'u64:
      return pgBadPhysical
  pgOk

proc nextTable(table: ptr PageTable, index: int, create, user: bool,
               outTable: var ptr PageTable): PagingError =
  let entry = table[index]
  if (entry and FlagPresent) != 0'u64:
    if (entry and FlagHuge) != 0'u64:
      return pgInvalidFlags
    if user and (entry and FlagUser) == 0'u64:
      # User walk requires U/S set at every level. Address-space subtrees are
      # exclusively owned, so promoting an intermediate entry is safe.
      table[index] = entry or FlagUser
    let childPhys = entry and PhysAddrMask
    let child = tableAt(childPhys)
    if child == nil:
      return pgBadPhysical
    outTable = child
    return pgOk
  if not create:
    return pgNotMapped
  let childPhys = allocFrame()
  if childPhys == 0'u64:
    return pgOutOfMemory
  let child = tableAt(childPhys)
  if child == nil:
    discard freeFrame(childPhys)
    return pgBadPhysical
  table[index] = childPhys or FlagPresent or FlagWritable or
    (if user: FlagUser else: 0'u64)
  outTable = child
  pgOk

proc pteSlotRoot(rootPhys, va: uint64, create, user: bool,
                 outSlot: var ptr uint64): PagingError =
  if rootPhys == 0'u64:
    return pgNotInitialized
  let root = tableAt(rootPhys)
  if root == nil:
    return pgBadPhysical

  var pdpt: ptr PageTable
  var pd: ptr PageTable
  var pt: ptr PageTable

  var err = nextTable(root, pml4Index(va), create, user, pdpt)
  if err != pgOk:
    return err
  err = nextTable(pdpt, pdptIndex(va), create, user, pd)
  if err != pgOk:
    return err
  err = nextTable(pd, pdIndex(va), create, user, pt)
  if err != pgOk:
    return err
  outSlot = addr pt[ptIndex(va)]
  pgOk

proc pteSlot(va: uint64, create: bool, outSlot: var ptr uint64): PagingError =
  if rootPhysValue == 0'u64:
    return pgNotInitialized
  pteSlotRoot(rootPhysValue, va, create, false, outSlot)

proc invalidateRange*(va, length: uint64): PagingError =
  ## Single-CPU TLB invalidation seam. Page tables have no hardware coherence:
  ## after changing translations software must explicitly invalidate each page.
  ## Require a page-aligned range so future range-batching on top of this
  ## interface has exact semantics.
  if length == 0'u64:
    return pgInvalidSize
  if not isPageAligned(va) or not isPageAligned(length):
    return pgUnaligned
  if va > MaxU64 - length:
    return pgNonCanonical
  if not isCanonical(va) or not isCanonical(va + length - 1'u64):
    return pgNonCanonical
  var page = va
  let finish = va + length
  while page < finish:
    invlpg(page)
    page += PageSize
  pgOk

proc mapPageInternal(va, pa: uint64, perms: PagePerms,
                     allowExisting: bool): PagingError =
  if rootPhysValue == 0'u64:
    return pgNotInitialized
  var err = validateAddress(va, pa, true)
  if err != pgOk:
    return err
  if va >= UserAddressSpaceBase and va < UserAddressSpaceLimit:
    return pgUserAddressRange
  err = validatePerms(perms, false)
  if err != pgOk:
    return err

  var slot: ptr uint64
  err = pteSlot(va, true, slot)
  if err != pgOk:
    return err

  let flags = leafFlags(perms)
  if (slot[] and FlagPresent) != 0'u64:
    if allowExisting and
        (slot[] and PhysAddrMask) == pa and
        ((slot[] and LeafFlagMask) == (flags and LeafFlagMask)):
      return pgOk
    return pgAlreadyMapped

  slot[] = pa or flags
  discard invalidateRange(va, PageSize)
  pgOk

proc mapPage*(va, pa: uint64, perms: PagePerms): PagingError =
  if not pagingReady:
    return pgNotInitialized
  mapPageInternal(va, pa, perms, false)

proc remapPage*(va, pa: uint64, perms: PagePerms): PagingError =
  if not pagingReady:
    return pgNotInitialized
  var err = validateAddress(va, pa, true)
  if err != pgOk:
    return err
  if va >= UserAddressSpaceBase and va < UserAddressSpaceLimit:
    return pgUserAddressRange
  err = validatePerms(perms, false)
  if err != pgOk:
    return err
  var slot: ptr uint64
  err = pteSlot(va, false, slot)
  if err != pgOk:
    return err
  if (slot[] and FlagPresent) == 0'u64:
    return pgNotMapped
  slot[] = pa or leafFlags(perms)
  discard invalidateRange(va, PageSize)
  pgOk

proc unmapPage*(va: uint64): PagingError =
  if not pagingReady:
    return pgNotInitialized
  var err = validateAddress(va, 0'u64, false)
  if err != pgOk:
    return err
  var slot: ptr uint64
  err = pteSlot(va, false, slot)
  if err != pgOk:
    return err
  if (slot[] and FlagPresent) == 0'u64:
    return pgNotMapped
  slot[] = 0'u64
  discard invalidateRange(va, PageSize)
  pgOk

proc lookupPage*(va: uint64, outPa: var uint64, outFlags: var uint64): bool =
  outPa = 0'u64
  outFlags = 0'u64
  if rootPhysValue == 0'u64 or not isCanonical(va):
    return false
  var slot: ptr uint64
  if pteSlot(va, false, slot) != pgOk:
    return false
  let entry = slot[]
  if (entry and FlagPresent) == 0'u64:
    return false
  outPa = entry and PhysAddrMask
  outFlags = entry and (not PhysAddrMask)
  true

proc bootFailPaging*(err: PagingError) {.noreturn.} =
  discard serial.writeString("KATANA: BOOT FAIL: ")
  case err
  of pgOk:
    discard serial.writeString("no paging error")
  of pgNotInitialized:
    discard serial.writeString("paging is not initialized")
  of pgAlreadyInitialized:
    discard serial.writeString("paging initialization already started")
  of pgUnaligned:
    discard serial.writeString("address or size is not page aligned")
  of pgNonCanonical:
    discard serial.writeString("virtual address is not canonical")
  of pgInvalidFlags:
    discard serial.writeString("invalid page permission combination")
  of pgUserUnsupported:
    discard serial.writeString("user-accessible mappings are out of scope")
  of pgAlreadyMapped:
    discard serial.writeString("virtual page is already mapped")
  of pgNotMapped:
    discard serial.writeString("virtual page is not mapped")
  of pgOutOfMemory:
    discard serial.writeString("out of physical frames for page tables")
  of pgBadPhysical:
    discard serial.writeString("invalid physical address or page-table link")
  of pgUsableRam:
    discard serial.writeString("MMIO range overlaps usable RAM")
  of pgInvalidSize:
    discard serial.writeString("invalid mapping size")
  of pgFiveLevel:
    discard serial.writeString("five-level paging is not supported")
  of pgNoPae:
    discard serial.writeString("PAE is not enabled")
  of pgPagingDisabled:
    discard serial.writeString("paging is not enabled")
  of pgNoNxe:
    discard serial.writeString("failed to enable EFER.NXE")
  of pgNoWriteProtect:
    discard serial.writeString("failed to enable CR0.WP")
  of pgNoPat:
    discard serial.writeString("CPU lacks page-attribute-table support")
  of pgBadPat:
    discard serial.writeString("unexpected IA32_PAT layout")
  of pgCr3Switch:
    discard serial.writeString("CR3 switch did not load kernel PML4")
  of pgInvalidAddressSpace:
    discard serial.writeString("invalid or kernel address-space root")
  of pgAddressSpaceActive:
    discard serial.writeString("address space is still active in CR3")
  of pgUserAddressRange:
    discard serial.writeString("virtual address is outside the user address space")
  discard serial.writeString("\n")
  katanaHalt()

proc pagingRootPhys*(): uint64 {.inline.} =
  rootPhysValue

proc pagingInitialized*(): bool {.inline.} =
  pagingReady

proc currentAddressSpaceRoot*(): uint64 {.inline.} =
  readCr3() and not PageMask

proc isUserVirtual*(va: uint64): bool {.inline.} =
  ## Canonical address inside the user arena, without requiring page alignment.
  isCanonical(va) and va >= UserAddressSpaceBase and va < UserAddressSpaceLimit

proc isUserAddress*(va: uint64): bool {.inline.} =
  isCanonical(va) and isPageAligned(va) and
    va >= UserAddressSpaceBase and va < UserAddressSpaceLimit

proc createAddressSpace*(aspace: var AddressSpace): PagingError =
  ## Allocate a fresh PML4 that shares every kernel entry (the low-half kernel
  ## VA arena and the higher half) but owns the user PML4 slot exclusively.
  aspace = AddressSpace(rootPhys: 0'u64)
  if not pagingReady or rootPhysValue == 0'u64:
    return pgNotInitialized
  let root = allocFrame()
  if root == 0'u64:
    return pgOutOfMemory
  let src = tableAt(rootPhysValue)
  let dst = tableAt(root)
  if src == nil or dst == nil:
    discard freeFrame(root)
    return pgBadPhysical
  if src[UserPml4Index] != 0'u64:
    discard freeFrame(root)
    return pgInvalidAddressSpace
  for i in 0 ..< PageTableEntries:
    if i == UserPml4Index:
      dst[i] = 0'u64
    else:
      dst[i] = src[i]
  aspace.rootPhys = root
  pgOk

proc switchAddressSpace*(rootPhys: uint64): PagingError =
  ## Activate an address-space root (space root or kernel root) in CR3.
  if not pagingReady:
    return pgNotInitialized
  if rootPhys == 0'u64 or not isPageAligned(rootPhys):
    return pgInvalidAddressSpace
  if currentAddressSpaceRoot() != rootPhys:
    writeCr3(rootPhys)
    if (readCr3() and not PageMask) != rootPhys:
      return pgCr3Switch
  pgOk

proc validateUserPerms(perms: PagePerms): PagingError =
  if not perms.user:
    return pgInvalidFlags
  if perms.cache != cpWriteBack:
    return pgInvalidFlags
  validatePerms(perms, true)

proc mapAddressSpacePage*(aspace: var AddressSpace, va, pa: uint64,
    perms: PagePerms): PagingError =
  if not pagingReady:
    return pgNotInitialized
  if aspace.rootPhys == 0'u64 or aspace.rootPhys == rootPhysValue:
    return pgInvalidAddressSpace
  var err = validateAddress(va, pa, true)
  if err != pgOk:
    return err
  if not isUserAddress(va):
    return pgUserAddressRange
  err = validateUserPerms(perms)
  if err != pgOk:
    return err
  var slot: ptr uint64
  err = pteSlotRoot(aspace.rootPhys, va, true, true, slot)
  if err != pgOk:
    return err
  if (slot[] and FlagPresent) != 0'u64:
    return pgAlreadyMapped
  slot[] = pa or leafFlags(perms)
  if currentAddressSpaceRoot() == aspace.rootPhys:
    discard invalidateRange(va, PageSize)
  pgOk

proc unmapAddressSpacePage*(aspace: var AddressSpace, va: uint64): PagingError =
  if not pagingReady:
    return pgNotInitialized
  if aspace.rootPhys == 0'u64 or aspace.rootPhys == rootPhysValue:
    return pgInvalidAddressSpace
  var err = validateAddress(va, 0'u64, false)
  if err != pgOk:
    return err
  if not isUserAddress(va):
    return pgUserAddressRange
  var slot: ptr uint64
  err = pteSlotRoot(aspace.rootPhys, va, false, true, slot)
  if err != pgOk:
    return err
  if (slot[] and FlagPresent) == 0'u64:
    return pgNotMapped
  slot[] = 0'u64
  if currentAddressSpaceRoot() == aspace.rootPhys:
    discard invalidateRange(va, PageSize)
  pgOk

proc lookupAddressSpacePage*(aspace: AddressSpace, va: uint64,
    outPa: var uint64, outFlags: var uint64): bool =
  outPa = 0'u64
  outFlags = 0'u64
  if not pagingReady or aspace.rootPhys == 0'u64 or not isCanonical(va):
    return false
  var slot: ptr uint64
  if pteSlotRoot(aspace.rootPhys, va, false, true, slot) != pgOk:
    return false
  let entry = slot[]
  if (entry and FlagPresent) == 0'u64:
    return false
  outPa = entry and PhysAddrMask
  outFlags = entry and (not PhysAddrMask)
  true

proc freeUserPageTable(phys: uint64, level: int): PagingError =
  let table = tableAt(phys)
  if table == nil:
    return pgBadPhysical
  for i in 0 ..< PageTableEntries:
    let entry = table[i]
    if (entry and FlagPresent) == 0'u64:
      continue
    let childPhys = entry and PhysAddrMask
    if level == 0:
      if not releaseFrame(childPhys):
        return pgBadPhysical
    else:
      let err = freeUserPageTable(childPhys, level - 1)
      if err != pgOk:
        return err
  if not freeFrame(phys):
    return pgBadPhysical
  pgOk

proc destroyAddressSpace*(aspace: var AddressSpace): PagingError =
  ## Drop one reference from every user-mapped leaf frame, free the private
  ## user page-table subtree and root, and clear the handle. Kernel entries
  ## are shared pointers and are never touched. Must not be active in CR3.
  if not pagingReady or rootPhysValue == 0'u64:
    return pgNotInitialized
  let root = aspace.rootPhys
  if root == 0'u64 or root == rootPhysValue:
    return pgInvalidAddressSpace
  if currentAddressSpaceRoot() == root:
    return pgAddressSpaceActive
  let rootTable = tableAt(root)
  if rootTable == nil:
    return pgBadPhysical
  let userEntry = rootTable[UserPml4Index]
  if (userEntry and FlagPresent) != 0'u64:
    if (userEntry and FlagHuge) != 0'u64:
      return pgInvalidFlags
    let err = freeUserPageTable(userEntry and PhysAddrMask, 2)
    if err != pgOk:
      return err
  rootTable[UserPml4Index] = 0'u64
  if not freeFrame(root):
    return pgBadPhysical
  aspace.rootPhys = 0'u64
  pgOk

proc cloneUserTable(srcPhys, dstPhys: uint64, level: int): PagingError =
  let src = tableAt(srcPhys)
  let dst = tableAt(dstPhys)
  if src == nil or dst == nil:
    return pgBadPhysical
  for i in 0 ..< PageTableEntries:
    let entry = src[i]
    if (entry and FlagPresent) == 0'u64:
      continue
    if (entry and FlagHuge) != 0'u64:
      return pgInvalidFlags
    let childPhys = entry and PhysAddrMask
    if level == 0:
      if not retainFrame(childPhys):
        return pgOutOfMemory
      dst[i] = entry
    else:
      let newChild = allocFrame()
      if newChild == 0'u64:
        return pgOutOfMemory
      dst[i] = newChild or (entry and (not PhysAddrMask))
      let err = cloneUserTable(childPhys, newChild, level - 1)
      if err != pgOk:
        return err
  pgOk

proc markCowTable(srcPhys, dstPhys: uint64, level: int, baseVa: uint64,
    sourceActive: bool) =
  let src = tableAt(srcPhys)
  let dst = tableAt(dstPhys)
  if src == nil or dst == nil:
    return
  let stride =
    if level == 2: 1'u64 shl 30
    elif level == 1: 1'u64 shl 21
    else: PageSize
  for i in 0 ..< PageTableEntries:
    let entry = src[i]
    if (entry and FlagPresent) == 0'u64:
      continue
    let childPhys = entry and PhysAddrMask
    if level == 0:
      if (entry and FlagWritable) != 0'u64:
        let flags = ((entry and (not PhysAddrMask)) and not FlagWritable) or
          FlagCow
        let dstPhysEntry = dst[i] and PhysAddrMask
        src[i] = childPhys or flags
        dst[i] = dstPhysEntry or flags
        if sourceActive:
          invlpg(baseVa + uint64(i) * PageSize)
      continue
    let dstChild = dst[i] and PhysAddrMask
    markCowTable(childPhys, dstChild, level - 1,
      baseVa + uint64(i) * stride, sourceActive)

proc cloneAddressSpace*(source: AddressSpace,
    outAspace: var AddressSpace): PagingError =
  ## Clone the user subtree of `source` into a fresh address space. Writable
  ## leaves are retained and marked copy-on-write read-only in both spaces;
  ## read-only leaves stay shared read-only. Kernel PML4 entries are shared,
  ## page-table pages are private. On failure the partial child is destroyed
  ## and the source is left untouched.
  outAspace = AddressSpace(rootPhys: 0'u64)
  if not pagingReady or rootPhysValue == 0'u64:
    return pgNotInitialized
  if source.rootPhys == 0'u64 or source.rootPhys == rootPhysValue:
    return pgInvalidAddressSpace
  let srcRoot = tableAt(source.rootPhys)
  if srcRoot == nil:
    return pgBadPhysical
  var err = createAddressSpace(outAspace)
  if err != pgOk:
    return err
  let dstRoot = tableAt(outAspace.rootPhys)
  if dstRoot == nil:
    discard destroyAddressSpace(outAspace)
    return pgBadPhysical
  let srcEntry = srcRoot[UserPml4Index]
  if (srcEntry and FlagPresent) != 0'u64:
    if (srcEntry and FlagHuge) != 0'u64:
      discard destroyAddressSpace(outAspace)
      return pgInvalidFlags
    let srcChild = srcEntry and PhysAddrMask
    let dstChild = allocFrame()
    if dstChild == 0'u64:
      discard destroyAddressSpace(outAspace)
      return pgOutOfMemory
    dstRoot[UserPml4Index] = dstChild or (srcEntry and (not PhysAddrMask))
    err = cloneUserTable(srcChild, dstChild, 2)
    if err != pgOk:
      discard destroyAddressSpace(outAspace)
      return err
    let sourceActive = currentAddressSpaceRoot() == source.rootPhys
    markCowTable(srcChild, dstChild, 2, UserAddressSpaceBase, sourceActive)
  pgOk

proc breakCowPage*(rootPhys, vaPage: uint64): CowFaultResult =
  ## Resolve one copy-on-write user write fault by copying the shared page into
  ## a fresh frame and installing it writable in the active address space.
  if not pagingReady or rootPhys == 0'u64 or rootPhys == rootPhysValue:
    return crNotCow
  if not isUserAddress(vaPage):
    return crNotCow
  var slot: ptr uint64
  let slotErr = pteSlotRoot(rootPhys, vaPage, false, true, slot)
  if slotErr == pgNotMapped:
    return crNotCow
  if slotErr != pgOk:
    return crBadPage
  let entry = slot[]
  if (entry and FlagPresent) == 0'u64 or
      (entry and FlagUser) == 0'u64:
    return crNotCow
  if (entry and FlagWritable) != 0'u64 or (entry and FlagCow) == 0'u64:
    return crNotCow
  let oldPhys = entry and PhysAddrMask
  let newPhys = allocFrame()
  if newPhys == 0'u64:
    cowFailureCountValue = cowFailureCountValue + 1'u64
    return crOutOfMemory
  var oldVirt, newVirt: uint64
  if not physToVirt(oldPhys, PageSize, oldVirt) or
      not physToVirt(newPhys, PageSize, newVirt):
    discard freeFrame(newPhys)
    cowFailureCountValue = cowFailureCountValue + 1'u64
    return crBadPage
  let srcWords = cast[ptr UncheckedArray[uint64]](oldVirt)
  let dstWords = cast[ptr UncheckedArray[uint64]](newVirt)
  for i in 0 ..< int(PageSize div 8'u64):
    dstWords[i] = srcWords[i]
  let newFlags = (entry and (not (PhysAddrMask or FlagCow))) or FlagWritable
  slot[] = newPhys or newFlags
  if currentAddressSpaceRoot() == rootPhys:
    invlpg(vaPage)
  if not releaseFrame(oldPhys):
    slot[] = entry
    if currentAddressSpaceRoot() == rootPhys:
      invlpg(vaPage)
    discard freeFrame(newPhys)
    cowFailureCountValue = cowFailureCountValue + 1'u64
    return crBadPage
  cowBreakCountValue = cowBreakCountValue + 1'u64
  crOk

proc tryBreakCowFault*(errorCode, cr2: uint64): CowFaultResult =
  ## Classify a #PF error code/CR2 pair as a user copy-on-write write fault and
  ## break it if possible. Returns crOk when the instruction should be retried.
  if (errorCode and 7'u64) != 7'u64:
    return crNotCow # Present + Write + User required
  if not isUserVirtual(cr2):
    return crNotCow
  let root = currentAddressSpaceRoot()
  if root == rootPhysValue:
    return crNotCow
  breakCowPage(root, alignDownPage(cr2))

proc prepareUserWriteRange*(va, length: uint64): CowFaultResult =
  ## Break COW pages in a user destination range before a kernel copy writes
  ## through `copyToUser`. Non-COW/unmapped pages are left untouched so the
  ## existing uaccess fault fixup still reports them as faults.
  if length == 0'u64:
    return crOk
  if va > MaxU64 - length:
    return crBadPage
  let limit = va + length
  if not isCanonical(va) or not isCanonical(limit - 1'u64):
    return crBadPage
  if va < UserAddressSpaceBase or limit > UserAddressSpaceLimit:
    return crBadPage
  let root = currentAddressSpaceRoot()
  if root == rootPhysValue:
    return crOk
  var page = alignDownPage(va)
  while page < limit:
    let res = breakCowPage(root, page)
    if res == crOutOfMemory or res == crBadPage:
      return res
    page += PageSize
  crOk

proc cowAuditSnapshot*(): CowAudit =
  result.breaks = cowBreakCountValue
  result.failures = cowFailureCountValue

proc mapVirtualRange(virtStart, virtEnd, physBase, virtBase: uint64,
                     perms: PagePerms): PagingError =
  if virtEnd <= virtStart:
    return pgOk
  if not isPageAligned(virtStart):
    return pgUnaligned
  if virtEnd > MaxU64 - PageMask:
    return pgBadPhysical
  let finish = alignUpPage(virtEnd)
  var page = virtStart
  while page < finish:
    if page < virtBase:
      return pgBadPhysical
    let offset = page - virtBase
    if offset > MaxU64 - physBase:
      return pgBadPhysical
    let pa = physBase + offset
    let err = mapPageInternal(page, pa, perms, false)
    if err != pgOk:
      return err
    page += PageSize
  pgOk

proc mapKernelImage(): PagingError =
  let requestsStart = cast[uint64](addr requestsStartSymbol)
  let requestsEnd = cast[uint64](addr requestsEndSymbol)
  let textStart = cast[uint64](addr textStartSymbol)
  let textEnd = cast[uint64](addr textEndSymbol)
  let rodataStart = cast[uint64](addr rodataStartSymbol)
  let rodataEnd = cast[uint64](addr rodataEndSymbol)
  let dataStart = cast[uint64](addr dataStartSymbol)
  let dataEnd = cast[uint64](addr dataEndSymbol)

  let kv = kernelVirtBase()
  let kp = kernelPhysBase()
  let kend = kv + kernelSizePages()
  if requestsStart < kv or requestsEnd > kend or
      textStart < requestsStart or textEnd < textStart or
      rodataStart < textEnd or rodataEnd < rodataStart or
      dataStart < rodataEnd or dataEnd < dataStart or dataEnd > kend:
    return pgBadPhysical
  if alignUpPage(requestsEnd) > textStart or
      alignUpPage(textEnd) > rodataStart or
      alignUpPage(rodataEnd) > dataStart:
    return pgBadPhysical

  let reqPerms = PagePerms(writable: true, executable: false, user: false,
                           cache: cpWriteBack)
  let textPerms = PagePerms(writable: false, executable: true, user: false,
                            cache: cpWriteBack)
  let roPerms = PagePerms(writable: false, executable: false, user: false,
                          cache: cpWriteBack)
  let dataPerms = PagePerms(writable: true, executable: false, user: false,
                            cache: cpWriteBack)

  var err = mapVirtualRange(requestsStart, requestsEnd, kp, kv, reqPerms)
  if err != pgOk:
    return err
  err = mapVirtualRange(textStart, textEnd, kp, kv, textPerms)
  if err != pgOk:
    return err
  err = mapVirtualRange(rodataStart, rodataEnd, kp, kv, roPerms)
  if err != pgOk:
    return err
  mapVirtualRange(dataStart, dataEnd, kp, kv, dataPerms)

proc mapHhdm(): PagingError =
  let offset = hhdmOffset()
  let perms = PagePerms(writable: true, executable: false, user: false,
                        cache: cpWriteBack)
  for i in 0 ..< memmapEntryCount():
    let e = memmapEntryAt(i)
    if not isHhdmMappingType(e.typ):
      continue
    var phys = alignDownPage(e.base)
    let finish = alignUpPage(e.base + e.length)
    while phys < finish:
      if phys > MaxU64 - offset:
        return pgBadPhysical
      let va = offset + phys
      if not isCanonical(va):
        return pgNonCanonical
      let err = mapPageInternal(va, phys, perms, true)
      if err != pgOk:
        return err
      phys += PageSize
  pgOk

proc pagingInit*(): PagingError =
  if pagingReady:
    return pgOk
  if rootPhysValue != 0'u64:
    return pgAlreadyInitialized
  if not memoryInitialized():
    return pgNotInitialized

  let cr4 = readCr4()
  if (cr4 and Cr4La57) != 0'u64:
    return pgFiveLevel
  if (cr4 and Cr4Pae) == 0'u64:
    return pgNoPae
  if (readCr0() and Cr0Pg) == 0'u64:
    return pgPagingDisabled

  let efer = readEfer() or EferNxe
  writeEfer(efer)
  if (readEfer() and EferNxe) == 0'u64:
    return pgNoNxe

  let cr0 = readCr0() or Cr0Wp
  writeCr0(cr0)
  if (readCr0() and Cr0Wp) == 0'u64:
    return pgNoWriteProtect

  if (cpuidLeaf1Edx() and CpuidPatBit) == 0'u32:
    return pgNoPat
  if not patLayoutMatchesLimine(readMsr(MsrPat)):
    return pgBadPat

  vaInit()

  let root = allocFrame()
  if root == 0'u64:
    return pgOutOfMemory
  rootPhysValue = root

  var err = mapKernelImage()
  if err != pgOk:
    return err
  err = mapHhdm()
  if err != pgOk:
    return err

  writeCr3(root)
  if (readCr3() and not PageMask) != root:
    return pgCr3Switch
  pagingReady = true
  pgOk

proc mapMmioRangePolicy*(va, phys, size: uint64,
                         cache: CachePolicy): PagingError =
  if not pagingReady:
    return pgNotInitialized
  if cache != cpUncacheable and cache != cpWriteCombining:
    return pgInvalidFlags
  if size == 0'u64 or not isPageAligned(size):
    return pgInvalidSize
  if not isPageAligned(va) or not isPageAligned(phys):
    return pgUnaligned
  if phys > MaxU64 - size or va > MaxU64 - size:
    return pgBadPhysical
  if not isCanonical(va) or not isCanonical(va + size - 1'u64):
    return pgNonCanonical
  if isUsableRange(phys, size):
    return pgUsableRam

  var offset = 0'u64
  while offset < size:
    var paTmp, flagsTmp: uint64
    if lookupPage(va + offset, paTmp, flagsTmp):
      return pgAlreadyMapped
    offset += PageSize

  let perms = PagePerms(writable: true, executable: false, user: false,
                        cache: cache)
  offset = 0'u64
  while offset < size:
    let err = mapPageInternal(va + offset, phys + offset, perms, false)
    if err != pgOk:
      var rollback = 0'u64
      while rollback < offset:
        discard unmapPage(va + rollback)
        rollback += PageSize
      return err
    offset += PageSize
  pgOk

proc mapMmioRange*(va, phys, size: uint64): PagingError =
  mapMmioRangePolicy(va, phys, size, cpUncacheable)

# --- Paging self-test -----------------------------------------------------

proc pagingTestFail(reason: string) {.noreturn.} =
  discard serial.writeString("KATANA: PAGING FAIL: ")
  discard serial.writeString(reason)
  discard serial.writeString("\n")
  katanaHalt()

proc expectMapping(va, expectedPhys: uint64, writable, executable: bool,
                   cache: CachePolicy, label: string) =
  var gotPhys, gotFlags: uint64
  if not lookupPage(va, gotPhys, gotFlags):
    pagingTestFail(label)
  if gotPhys != expectedPhys:
    pagingTestFail(label)
  var expected = FlagPresent
  if writable:
    expected = expected or FlagWritable
  if not executable:
    expected = expected or FlagNx
  case cache
  of cpWriteBack:
    discard
  of cpUncacheable:
    expected = expected or FlagPcd
  of cpWriteCombining:
    expected = expected or FlagPat or FlagPwt
  if (gotFlags and LeafFlagMask) != expected:
    pagingTestFail(label)

proc setFrameWord(phys, value: uint64, label: string) =
  var virt: uint64
  if not physToVirt(phys, PageSize, virt):
    pagingTestFail(label)
  cast[ptr uint64](virt)[] = value

proc allocTestWindow(pages: uint64, label: string): VaWindow =
  if vaAllocPages(pages, result) != vaOk:
    pagingTestFail(label)

proc releaseTestWindow(window: VaWindow, label: string) =
  if vaRelease(window) != vaOk:
    pagingTestFail(label)

proc findMmioTestPage(outPhys: var uint64): bool =
  for i in 0 ..< memmapEntryCount():
    let e = memmapEntryAt(i)
    if e.typ != MemmapReserved and e.typ != MemmapReservedMapped and
        e.typ != MemmapFramebuffer:
      continue
    let start = alignUpPage(e.base)
    let finish = e.base + e.length
    if start < finish and PageSize <= finish - start:
      outPhys = start
      return true
  false

proc runPagingSelfTest() =
  if (readCr0() and Cr0Wp) == 0'u64:
    pagingTestFail("CR0.WP is clear")
  if (readEfer() and EferNxe) == 0'u64:
    pagingTestFail("EFER.NXE is clear")
  if (readCr4() and Cr4La57) != 0'u64:
    pagingTestFail("five-level paging is active")
  if (readCr3() and not PageMask) != pagingRootPhys():
    pagingTestFail("CR3 does not point at the kernel PML4")

  let kv = kernelVirtBase()
  let kp = kernelPhysBase()
  let requestsStart = cast[uint64](addr requestsStartSymbol)
  let textStart = cast[uint64](addr textStartSymbol)
  let rodataStart = cast[uint64](addr rodataStartSymbol)
  let dataStart = cast[uint64](addr dataStartSymbol)
  expectMapping(requestsStart, kp + (requestsStart - kv), true, false,
                cpWriteBack, "kernel requests mapping")
  expectMapping(textStart, kp + (textStart - kv), false, true,
                cpWriteBack, "kernel text mapping")
  expectMapping(rodataStart, kp + (rodataStart - kv), false, false,
                cpWriteBack, "kernel rodata mapping")
  expectMapping(dataStart, kp + (dataStart - kv), true, false,
                cpWriteBack, "kernel data mapping")

  var usableBase = 0'u64
  var foundUsable = false
  for i in 0 ..< memmapEntryCount():
    let e = memmapEntryAt(i)
    if e.typ == MemmapUsable and e.length >= PageSize:
      usableBase = alignDownPage(e.base)
      foundUsable = true
      break
  if not foundUsable:
    pagingTestFail("no usable page for HHDM check")
  expectMapping(hhdmOffset() + usableBase, usableBase, true, false,
                cpWriteBack, "HHDM mapping")

  let rw = PagePerms(writable: true, executable: false, user: false,
                     cache: cpWriteBack)
  let mapWindow = allocTestWindow(2'u64, "paging test VA window exhausted")
  let mapVa = mapWindow.base
  let unmappedWindow = allocTestWindow(1'u64, "unmapped test VA window exhausted")
  let unmappedVa = unmappedWindow.base
  let frameA = allocFrame()
  let frameB = allocFrame()
  if frameA == 0'u64 or frameB == 0'u64:
    pagingTestFail("could not allocate test frames")

  if mapPage(mapVa, frameA, rw) != pgOk:
    pagingTestFail("fresh map failed")
  let mapped = cast[ptr uint64](mapVa)
  mapped[] = 0x1122334455667788'u64
  if mapped[] != 0x1122334455667788'u64:
    pagingTestFail("fresh mapping readback mismatch")
  expectMapping(mapVa, frameA, true, false, cpWriteBack,
                "fresh mapping flags")

  setFrameWord(frameB, 0x8877665544332211'u64, "frame B write failed")
  if remapPage(mapVa, frameB, rw) != pgOk:
    pagingTestFail("remap failed")
  if mapped[] != 0x8877665544332211'u64:
    pagingTestFail("TLB did not observe remapped frame")
  expectMapping(mapVa, frameB, true, false, cpWriteBack,
                "remapped mapping flags")

  if mapPage(mapVa, frameA, rw) != pgAlreadyMapped:
    pagingTestFail("remap target accepted as fresh map")
  if mapPage(mapVa + 1'u64, frameA, rw) != pgUnaligned:
    pagingTestFail("unaligned virtual map accepted")
  if mapPage(TestNonCanonicalVa, frameA, rw) != pgNonCanonical:
    pagingTestFail("non-canonical virtual map accepted")
  let badWx = PagePerms(writable: true, executable: true, user: false,
                        cache: cpWriteBack)
  if mapPage(mapVa + PageSize, frameA, badWx) != pgInvalidFlags:
    pagingTestFail("writable+executable mapping accepted")
  let badUser = PagePerms(writable: true, executable: false, user: true,
                          cache: cpWriteBack)
  if mapPage(mapVa + PageSize, frameA, badUser) != pgUserUnsupported:
    pagingTestFail("user mapping accepted")
  if mapPage(mapVa + PageSize, 0x0010000000000000'u64,
             rw) != pgBadPhysical:
    pagingTestFail("out-of-range physical map accepted")
  if unmapPage(unmappedVa) != pgNotMapped:
    pagingTestFail("unmap of unmapped page succeeded")
  if remapPage(unmappedVa, frameA, rw) != pgNotMapped:
    pagingTestFail("remap of unmapped page succeeded")

  if unmapPage(mapVa) != pgOk:
    pagingTestFail("unmap failed")
  var gonePhys, goneFlags: uint64
  if lookupPage(mapVa, gonePhys, goneFlags):
    pagingTestFail("unmapped page still present")
  if not freeFrame(frameA) or not freeFrame(frameB):
    pagingTestFail("could not free test frames")

  var mmioPhys = 0'u64
  if not findMmioTestPage(mmioPhys):
    pagingTestFail("no reserved MMIO test page found")
  let mmioWindow = allocTestWindow(1'u64, "MMIO test VA window exhausted")
  let mmioVa = mmioWindow.base
  if mapMmioRange(mmioVa, mmioPhys, PageSize) != pgOk:
    pagingTestFail("MMIO mapping failed")
  expectMapping(mmioVa, mmioPhys, true, false, cpUncacheable,
                "MMIO cache-policy flags")
  if unmapPage(mmioVa) != pgOk:
    pagingTestFail("MMIO unmap failed")

  if mapMmioRangePolicy(mmioVa, mmioPhys, PageSize,
                        cpWriteCombining) != pgOk:
    pagingTestFail("WC MMIO mapping failed")
  expectMapping(mmioVa, mmioPhys, true, false, cpWriteCombining,
                "WC MMIO cache-policy flags")
  if mapMmioRangePolicy(mmioVa, mmioPhys, PageSize,
                        cpWriteBack) != pgInvalidFlags:
    pagingTestFail("write-back MMIO mapping accepted")
  if unmapPage(mmioVa) != pgOk:
    pagingTestFail("WC MMIO unmap failed")

  if mapMmioRange(mmioVa, usableBase, PageSize) != pgUsableRam:
    pagingTestFail("MMIO mapping of usable RAM accepted")
  if mapMmioRange(mmioVa + 1'u64, mmioPhys, PageSize) != pgUnaligned:
    pagingTestFail("unaligned MMIO mapping accepted")
  if mapMmioRange(mmioVa, mmioPhys + 1'u64, PageSize) != pgUnaligned:
    pagingTestFail("unaligned MMIO physical address accepted")
  if mapMmioRange(mmioVa, mmioPhys, 0'u64) != pgInvalidSize:
    pagingTestFail("zero-size MMIO mapping accepted")
  if mapMmioRange(mmioVa, mmioPhys, PageSize + 1'u64) != pgInvalidSize:
    pagingTestFail("unaligned MMIO size accepted")
  if lookupPage(mmioVa, gonePhys, goneFlags):
    pagingTestFail("rejected MMIO mapping left a PTE")

  releaseTestWindow(mmioWindow, "MMIO test VA release failed")
  releaseTestWindow(unmappedWindow, "unmapped test VA release failed")
  releaseTestWindow(mapWindow, "paging test VA release failed")

  discard serial.writeString("KATANA: PAGING OK\n")
  katanaHalt()

proc pagingTestVariant*(): int =
  when KatanaPagingTest >= 0:
    KatanaPagingTest
  else:
    -1

proc runPagingTest*(which: int) =
  case which
  of 1:
    runPagingSelfTest()
  of 10:
    let window = allocTestWindow(1'u64, "unmapped test VA window exhausted")
    discard testReadU64(window.base)
    pagingTestFail("expected unmapped-read #PF")
  of 11:
    testWriteU64(cast[uint64](addr textStartSymbol))
    pagingTestFail("expected read-only-write #PF")
  of 12:
    let window = allocTestWindow(1'u64, "NX test VA window exhausted")
    let frame = allocFrame()
    if frame == 0'u64:
      pagingTestFail("could not allocate NX test frame")
    var virt: uint64
    if not physToVirt(frame, PageSize, virt):
      pagingTestFail("NX test frame is not HHDM mapped")
    cast[ptr uint8](virt)[] = 0xC3'u8 # ret
    let perms = PagePerms(writable: true, executable: false, user: false,
                          cache: cpWriteBack)
    if mapPage(window.base, frame, perms) != pgOk:
      pagingTestFail("could not map NX test page")
    testCallAddr(window.base)
    pagingTestFail("expected NX-execute #PF")
  of 13:
    let window = allocTestWindow(1'u64, "unmap test VA window exhausted")
    let frame = allocFrame()
    if frame == 0'u64:
      pagingTestFail("could not allocate unmap test frame")
    let perms = PagePerms(writable: true, executable: false, user: false,
                          cache: cpWriteBack)
    if mapPage(window.base, frame, perms) != pgOk:
      pagingTestFail("could not map unmap test page")
    let mapped = cast[ptr uint64](window.base)
    mapped[] = 0xCAFEBABE12345678'u64
    if mapped[] != 0xCAFEBABE12345678'u64:
      pagingTestFail("unmap test mapping readback failed")
    if unmapPage(window.base) != pgOk:
      pagingTestFail("unmap test unmap failed")
    discard testReadU64(window.base)
    pagingTestFail("expected stale-unmap #PF")
  else:
    pagingTestFail("bad paging test variant")
