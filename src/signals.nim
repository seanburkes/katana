## Minimal signal numbers and flag helpers shared by the terminal line
## discipline, task signal state, and syscall layer.
##
## This milestone supports only default-terminate and ignore actions; custom
## user handlers and signal frames belong to a later milestone.

const
  SignalInt* = 2'u64
  SignalQuit* = 3'u64
  SignalKill* = 9'u64
  SignalTerm* = 15'u64
  SignalCont* = 18'u64
  SignalStop* = 19'u64
  SignalTstp* = 20'u64
  SignalMax* = 31'u64

  SignalDefaultAction* = 0'u64
  SignalIgnoreAction* = 1'u64

  WaitStoppedTag* = 0x4000000000000000'u64
  WaitOptionStopped* = 1'u64
  WaitOptionNoHang* = 2'u64

  SignalSupportedMask* =
    (1'u64 shl int(SignalInt)) or
    (1'u64 shl int(SignalQuit)) or
    (1'u64 shl int(SignalKill)) or
    (1'u64 shl int(SignalTerm)) or
    (1'u64 shl int(SignalCont)) or
    (1'u64 shl int(SignalStop)) or
    (1'u64 shl int(SignalTstp))

proc signalIsSupported*(sig: uint64): bool {.inline.} =
  sig >= 1'u64 and sig <= SignalMax and
    (SignalSupportedMask and (1'u64 shl int(sig))) != 0'u64

proc signalBit*(sig: uint64): uint64 {.inline.} =
  if sig > SignalMax:
    return 0'u64
  1'u64 shl int(sig)

proc signalExitStatus*(sig: uint64): uint64 {.inline.} =
  128'u64 + sig

proc signalDefaultStops*(sig: uint64): bool {.inline.} =
  sig == SignalStop or sig == SignalTstp

proc signalDefaultTerminates*(sig: uint64): bool {.inline.} =
  sig == SignalInt or sig == SignalQuit or sig == SignalKill or
    sig == SignalTerm

proc signalCannotIgnore*(sig: uint64): bool {.inline.} =
  sig == SignalKill or sig == SignalStop or sig == SignalCont
