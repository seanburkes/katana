## Discovery and sector I/O for the dedicated KATFS2 writable data disk.
##
## The data disk is a fixed-size 16 MiB virtio-blk device (32768 sectors). The
## 64 MiB boot disk and the 1 MiB hardware-test disks are ignored by capacity,
## so mounting storage never disturbs existing VirtIO self-test baselines.

import ./pci
import ./virtioblk

const
  DataDiskSectors* = 32768'u64
  DataDiskBytes* = DataDiskSectors * VirtioSectorSize

type
  BlockDevError* = enum
    bdOk,
    bdPciFailed,
    bdNoDataDisk,
    bdInitFailed,
    bdIoFailed

proc isVirtioBlockDevice(dev: PciDevice): bool =
  if dev.vendorId != 0x1AF4'u16:
    return false
  dev.deviceId == 0x1001'u16 or dev.deviceId == 0x1042'u16 or
    dev.classCode == 0x01'u8

proc blockdevDiscoverDataDisk*(outDev: var VirtioBlkDevice): BlockDevError =
  if pciInit() != pcOk:
    return bdPciFailed
  var devices: array[MaxPciDevices, PciDevice]
  var count = 0
  var total = 0'u64
  if pciEnumerate(devices, count, total) != pcOk:
    return bdPciFailed
  for i in 0 ..< count:
    let d = devices[i]
    if not isVirtioBlockDevice(d):
      continue
    var cap = 0'u64
    if virtioProbeBlkCapacity(d, cap) != vbOk:
      continue
    if cap != DataDiskSectors:
      continue
    let err = virtioBlkInit(d, outDev, vbmPoll)
    if err != vbOk:
      return bdInitFailed
    return bdOk
  bdNoDataDisk

proc blockdevReadSector*(dev: var VirtioBlkDevice, sector: uint64,
    buf: pointer): BlockDevError =
  if virtioBlkReadSector(dev, sector, buf) != vbOk:
    bdIoFailed
  else:
    bdOk

proc blockdevWriteSector*(dev: var VirtioBlkDevice, sector: uint64,
    buf: pointer): BlockDevError =
  if virtioBlkWriteSector(dev, sector, buf) != vbOk:
    bdIoFailed
  else:
    bdOk

proc blockdevFlush*(dev: var VirtioBlkDevice): BlockDevError =
  if virtioBlkFlush(dev) != vbOk:
    bdIoFailed
  else:
    bdOk

proc blockdevShutdown*(dev: var VirtioBlkDevice) =
  virtioBlkShutdown(dev)
