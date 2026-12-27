## Pure per-frame DMA lease authority state machine.
##
## A frame's state records who may still access it:
##   Free     - no lease.
##   Leased   - the device owns the frame; the CPU has not published a reference.
##   Queued   - one or more published descriptor chains or queue attachments may
##              still reference the frame; the device may access it.
##   Retiring - a stop/reset was requested; no new references are accepted, late
##              completions may still arrive, and release stays refused.
##   Retired  - the device-reset retirement barrier was observed; the device can
##              no longer access the frame and release is allowed.
##
## Epochs live in the lease table, not in this pure state, so stale tokens are
## rejected before a transition is attempted.

const
  DmaMaxChains* = 64
  DmaQueueRef* = 63'u16 # reserved reference bit for queue ring ownership

type
  DmaLeaseState* = enum
    dlsFree,
    dlsLeased,
    dlsQueued,
    dlsRetiring,
    dlsRetired

  DmaLeaseEvent* = enum
    dleAlloc,
    dlePublish,
    dleComplete,
    dleBeginRetire,
    dleConfirmReset,
    dleRelease

  DmaLeaseError* = enum
    dleOk,
    dleInvalidLease,
    dleStaleEpoch,
    dleWrongState,
    dleBadChain,
    dleChainAlreadyQueued,
    dleChainNotQueued

  DmaLeaseStep* = object
    state*: DmaLeaseState
    refs*: uint64
    err*: DmaLeaseError

proc dmaLeaseStep*(state: DmaLeaseState, refs: uint64,
                   event: DmaLeaseEvent,
                   chain: uint16 = 0'u16): DmaLeaseStep =
  ## Apply one authority event without touching memory. On error the returned
  ## state and reference mask are unchanged.
  result = DmaLeaseStep(state: state, refs: refs, err: dleOk)
  let chainEvent = event == dlePublish or event == dleComplete
  if chainEvent and chain >= uint16(DmaMaxChains):
    result.err = dleBadChain
    return
  let bit = if chainEvent: 1'u64 shl int(chain) else: 0'u64

  case event
  of dleAlloc:
    if state != dlsFree or refs != 0'u64:
      result.err = dleWrongState
    else:
      result.state = dlsLeased
  of dlePublish:
    if state != dlsLeased and state != dlsQueued:
      result.err = dleWrongState
    elif (refs and bit) != 0'u64:
      result.err = dleChainAlreadyQueued
    else:
      result.refs = refs or bit
      result.state = dlsQueued
  of dleComplete:
    if state != dlsQueued and state != dlsRetiring:
      result.err = dleWrongState
    elif (refs and bit) == 0'u64:
      result.err = dleChainNotQueued
    else:
      result.refs = refs and not bit
      if state == dlsQueued and result.refs == 0'u64:
        result.state = dlsLeased
  of dleBeginRetire:
    if state != dlsLeased and state != dlsQueued:
      result.err = dleWrongState
    else:
      result.state = dlsRetiring
  of dleConfirmReset:
    if state == dlsFree:
      result.err = dleWrongState
    else:
      result.refs = 0'u64
      result.state = dlsRetired
  of dleRelease:
    if state != dlsLeased and state != dlsRetired:
      result.err = dleWrongState
    elif refs != 0'u64:
      result.err = dleWrongState
    else:
      result.refs = 0'u64
      result.state = dlsFree
