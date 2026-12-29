# 35. Forward Incremental History Search

Suppose you press `Ctrl-R`, type `log`, and walk back to an older command that
happens to contain `log`. The line you actually want is a newer command that
also contains `log`. With only reverse search you have two clumsy choices:
press `Ctrl-G` and start over, or keep pressing `Ctrl-R` hoping the ring wraps.
It never wraps, so the newer match is unreachable without a fresh search.

A full readline line editor therefore treats history search as a *directional
view*. `Ctrl-R` walks toward older history and `Ctrl-S` walks toward newer
history, and pressing either key while a search is active switches direction
from the current match. The query, the bounded ring, and the status row stay
the same; only the direction of the next match changes. This milestone adds
that forward direction without giving the search view its own copy of the
line.

## One view, two directions

Milestone 34 stored the search view in `LineDiscipline` beside the history
ring: an active flag, a bounded query, the matched history age, and the
number of display cells currently occupied on the status row. This slice adds
one boolean next to them (`src/line.nim:109`):

```text
  searchActive       true while a search status line is visible
  searchForward      false = walk toward older entries, true = toward newer
  searchQuery[256]   canonical UTF-8 bytes typed since search started
  searchQueryLen     used bytes in searchQuery
  searchMatchPos     history age (1 = newest, historyCount = oldest), 0 = none
  searchScreenCells  display cells occupied by the current status row
```

Ages are the same coordinate system Up/Down and reverse search already use.
The newest entry is age `1`, the oldest live entry is age `historyCount`:

```text
              older  <-------------------------  newer
              age 8        age 3      age 2        age 1
  Ctrl-S  -->  oldest       ...        ...          newest
  Ctrl-R  <--  oldest       ...        ...          newest
```

`resetSearch()` still runs from `resetEdit()` on submission, Ctrl-C/Ctrl-Z
discard, and history-line loading, and from `lineSetFlags()` when canonical
mode is left. It now clears `searchForward` too (`src/line.nim:140`), so a
direction cannot leak into the next prompt or a raw-mode round trip.
`acceptSearch()` and `cancelSearch()` clear the same fields explicitly
(`src/line.nim:980`, `src/line.nim:998`).

## Matching from either boundary

The substring predicate from milestone 34 did not need to change. What
changes is the order in which ages are visited. `findHistoryMatchBackward()`
starts at a lower age and increments toward older entries, exactly as before.
`findHistoryMatchForward()` (`src/line.nim:817`) takes an upper age bound,
clamps it to `historyCount`, and decrements toward age `1`:

```text
  startAge = historyCount (oldest)
  age = clamp(startAge, historyCount)
  while age >= 1:
      if historyEntryContains(age, query): return age
      age = age - 1
  return 0
```

So an empty forward query naturally matches the oldest history entry, while
an empty reverse query still matches the newest. Typed query edits call
`searchQueryChanged()` (`src/line.nim:948`), which re-runs the match from the
active direction's boundary: newest for reverse, oldest for forward. Narrowing
the query always jumps to the extreme matching entry in the search direction,
matching the behavior of `Ctrl-R` in milestone 34.

## Stepping, switching, and status prefixes

`searchStep(forward, ...)` (`src/line.nim:885`) owns all transitions. It has
three cases:

1. **Starting a search** activates the view, sets the direction, seeds an
   empty query, and finds the boundary match: `historyCount` for forward or
   `1` for reverse. It redraws over the existing edit row and increments either
   `forwardSearches` or `reverseSearches`.
2. **Switching direction** happens when the active flag disagrees with the
   requested direction. Starting from the current match, a switch to reverse
   searches ages `matchPos + 1` and up; a switch to forward searches
   `matchPos - 1` and down. If the current match is already at the bound in
   the new direction there is no next match, so the current entry stays on
   screen while the prefix changes; the direction audit counter still advances
   because the view changed. A failed search has `matchPos == 0` and restarts
   from the requested boundary, though a query with no match anywhere remains
   failed.
3. **Advancing** in the same direction looks strictly past the current match.
   Forward search only looks when `matchPos > 1` and calls
   `findHistoryMatchForward(matchPos - 1)`; reverse search calls
   `findHistoryMatchBackward(matchPos + 1)`. A zero result leaves the match,
   display, and counters untouched, so pressing `Ctrl-S` at the newest match
   is a silent no-op just like pressing `Ctrl-R` at the oldest.

The status renderer chooses its prefix from the direction and whether a match
exists (`src/line.nim:832`, `src/line.nim:848`):

```text
  reverse match   (reverse-i-search) '<query>': <match>
  reverse failed  (failed reverse-i-search) '<query>': 
  forward match   (i-search) '<query>': <match>
  forward failed  (failed i-search) '<query>': 
```

The forward prefixes are shorter (`12` and `19` cells instead of `20` and
`27`), so the same display-cell redraw helper now blanks more of the old tail
when switching from reverse to forward or cancelling a long forward status.
Cell widths still come from `textDisplayCells()`, which counts UTF-8 scalar
display cells rather than bytes.

## Commands in either direction

`Ctrl-S` is byte `0x13`. It is handled in the same two places as `Ctrl-R`:
inside search mode in `handleSearchAsciiByte()` (`src/line.nim:1020`), and in
normal canonical editing in `processAsciiByte()` (`src/line.nim:1054`), where
`Ctrl-R` calls `searchStep(false, ...)` and `Ctrl-S` calls
`searchStep(true, ...)`.

Everything else about the view is shared. Printable ASCII and valid UTF-8
scalars append to the bounded query; scalar-aware Backspace removes one whole
scalar and re-searches; overflow increments `overflows` without corrupting the
query; Enter accepts a match into the edit buffer or submits the untouched
draft after a failed search; Ctrl-G cancels and increments `searchCancels`;
Ctrl-C/Ctrl-Z cancel and then keep their discard-and-signal behavior; escape
sequences remain consumed rather than interpreted; and leaving canonical mode
clears the direction along with the rest of search state.

## Model tests and a live COM1 transcript

`src/linetest.nim` gains four model tests (`src/linetest.nim:981`):

- `testForwardSearchDisplayAndAdvance()` seeds `alpha one`, `beta two`, and
  `gamma three`, verifies that `Ctrl-S` starts on the oldest entry, walks newer
  on each repeat, stops silently at the newest, switches to reverse with
  `Ctrl-R` (moving one entry older), switches back to forward with `Ctrl-S`,
  and cancels with `Ctrl-G` restoring the draft;
- `testForwardSearchQueryAndFailure()` verifies that typing `echo n` re-searches
  from the oldest boundary and jumps from `echo old one` to `echo new one`,
  that a non-matching character renders `(failed i-search) 'echo nz': `, and
  that Enter on the failed search submits the original draft;
- `testForwardSearchUtf8Accept()` verifies a multi-byte query scalar, scalar
  Backspace, and accepting `café` with the matching display-cell redraw;
- `testForwardSearchBoundsAndSignals()` covers empty history, query capacity
  overflow, Ctrl-C signal delivery, and raw/canonical round-trip clearing the
  forward view.

The live shell test in `tools/boot/test-tty.sh:272` seeds `echo fwdold` and
`echo fwdnew`, then sends `Ctrl-S`, `fwd`, `Ctrl-S`, and Enter:

```text
host sends:  echo fwdold <NL> echo fwdnew <NL> <Ctrl-S> f w d <Ctrl-S> <NL>
serial out:  (i-search) '': echo one three
             (\x08) x29
             (i-search) 'f': echo fwdold
             (space) x2
             (\x08) x2
             (\x08) x27
             (i-search) 'fw': echo fwdold
             (\x08) x28
             (i-search) 'fwd': echo fwdold
             (\x08) x29
             (i-search) 'fwd': echo fwdnew
             (\x08) x29
             echo fwdnew
             (space) x18
             (\x08) x18
             fwdnew
             katana:/>
```

Walking through those bytes shows the direction model in action. The ring is
full (eight entries), so the initial empty forward query displays the oldest
entry, `echo one three`. Typing `f` jumps from the oldest boundary to the
oldest *matching* entry, `echo fwdold`; adding `w` and `d` keeps that match and
only changes the query text. The second `Ctrl-S` advances from `fwdold` to the
newer `fwdnew`. Enter then accepts `fwdnew`, blanks the status row back to the
11-cell showing line `echo fwdnew`, and submits it.

The observed scoped test run was:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary now carries `forwardSearches` between `reverseSearches` and
`searchCancels`:

```text
TTY: summary lines=86 erases=7 interrupts=5 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=43 historyRecalls=17 escapesIgnored=6 wordErases=9 tailKills=1 yanks=10 wordMoves=10 wordKills=2 killCoalesces=3 yankPops=12 reverseSearches=10 forwardSearches=9 searchCancels=4
```

The scoped regression commands also passed:

```text
$ just check
...
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 6290 ms
check: build 12067 ms, elf 616 ms, boot 6296 ms, total 18979 ms
$ just test-utf8
  ok    live: /bin/utf8probe raw UTF-8 stream, fallback/wide/combining cells (build/serial-utf8.bin)
utf8: all variants passed
$ just test-console
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once (build/serial-console-0.bin)
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once (build/serial-console-1.bin)
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once (build/serial-console-2.bin)
console: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- pure model: exact status/redraw byte sequences for forward entry at the
  oldest entry, repeated `Ctrl-S` advances toward newer matches, exhausted
  repeat no-op, query re-search from the oldest boundary, failed forward
  display, failed-search draft submit, direction switching both ways, Ctrl-G
  restore, UTF-8 query/backspace/accept, empty history, query overflow, Ctrl-C
  signal, and raw/canonical round-trip clearing direction state;
- live shell: exact COM1 byte transcript for `Ctrl-S` forward search narrowing
  to `echo fwdold`, advancing to `echo fwdnew`, and submitting it with Enter,
  with matching shell output and clean shutdown;
- regression: `just check`, `just test-utf8`, and `just test-console` passed
  alongside `just test-tty`; ELF contract checks and boot smoke passed.

Not implemented or verified:

- no search wrapping past either history end, smart-case or regex matching, or
  forward-search history;
- no tab completion, history persistence across reboot, or configurable keymap;
- escape sequences during search are still consumed rather than interpreted,
  so cursor movement and history keys require cancelling first;
- no multi-row wrap-aware redraw; the status remains a single terminal row over
  the bounded 8-entry history ring.

## Summary

1. `searchForward` extends the existing search view instead of copying the
   draft: `Ctrl-R` searches toward older ages and `Ctrl-S` toward newer ages,
   sharing the same bounded query and substring predicate.
2. `findHistoryMatchForward()` walks from an upper age bound down to the newest
   entry; typed query changes re-search from the active boundary, and pressing
   the opposite search key switches direction from the current match.
3. Forward and failed-forward status rows reuse the single-row display-cell
   redraw helper with shorter prefixes; Enter, Ctrl-G, Ctrl-C, overflow, UTF-8,
   and canonical-mode resets behave identically in both directions.
4. `forwardSearches` audits forward entries, switches, and advances; model and
   live COM1 tests cover the path alongside `just check`, `test-utf8`, and
   `test-console`.

## Things to try

- Seed three history entries, press `Ctrl-S`, then press `Ctrl-R` immediately.
  Which entry is displayed before and after the switch, and why does the
  reverse prefix have a different width?
- Start a forward search at a prompt holding a draft, narrow the query, then
  press `Ctrl-G`. Which bytes on the row are backspaces, which are blanks, and
  how many cell erases are needed to restore the draft?
- Type a wide UTF-8 scalar into a forward query and press Backspace. How many
  query bytes are removed, and how many display cells does the status reclaim?
- Fill a forward query past `LineHistorySize` and press `Ctrl-S`. Which counter
  increases, and why does the match not change?
