## Allocation-free interrupt telemetry: per-vector counters and a small ring of
## recent ISR duration samples. Recording happens in the shared dispatch path
## with interrupts disabled; readers should hold an IRQ guard while taking a
## consistent snapshot.

const
  IrqTelemetryVectors* = 256
  IrqSampleCapacity* = 32

type
  IrqVectorStat* = object
    count*: uint64
    maxDurationTsc*: uint64
    lastDurationTsc*: uint64

  IrqSample* = object
    vector*: uint16
    durationTsc*: uint64
    entryTsc*: uint64
    exitTsc*: uint64

var
  vectorStats: array[IrqTelemetryVectors, IrqVectorStat]
  samples: array[IrqSampleCapacity, IrqSample]
  totalSamplesValue {.volatile.}: uint64 = 0

proc telemetryReset*() =
  for i in 0 ..< IrqTelemetryVectors:
    vectorStats[i] = IrqVectorStat()
  for i in 0 ..< IrqSampleCapacity:
    samples[i] = IrqSample()
  totalSamplesValue = 0'u64

proc telemetryRecord*(vector: int, entryTsc, exitTsc: uint64) =
  if vector < 0 or vector >= IrqTelemetryVectors:
    return
  let duration =
    if exitTsc >= entryTsc: exitTsc - entryTsc
    else: 0'u64
  var stat = addr vectorStats[vector]
  stat.count = stat.count + 1'u64
  stat.lastDurationTsc = duration
  if duration > stat.maxDurationTsc:
    stat.maxDurationTsc = duration
  let slot = int(totalSamplesValue mod uint64(IrqSampleCapacity))
  samples[slot] = IrqSample(
    vector: uint16(vector),
    durationTsc: duration,
    entryTsc: entryTsc,
    exitTsc: exitTsc)
  totalSamplesValue = totalSamplesValue + 1'u64

proc telemetryTotalSamples*(): uint64 {.inline.} =
  totalSamplesValue

proc telemetryVectorStat*(vector: int,
    stat: var IrqVectorStat): bool =
  if vector < 0 or vector >= IrqTelemetryVectors:
    return false
  stat = vectorStats[vector]
  true

proc telemetryRingCount*(): int {.inline.} =
  let total = totalSamplesValue
  if total >= uint64(IrqSampleCapacity):
    IrqSampleCapacity
  else:
    int(total)

proc telemetryRingSample*(index: int, sample: var IrqSample): bool =
  let count = telemetryRingCount()
  if index < 0 or index >= count:
    return false
  let total = totalSamplesValue
  var slot: int
  if total <= uint64(IrqSampleCapacity):
    slot = index
  else:
    let oldest = total mod uint64(IrqSampleCapacity)
    slot = int((oldest + uint64(index)) mod uint64(IrqSampleCapacity))
  sample = samples[slot]
  true
