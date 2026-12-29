# 34. Incremental Reverse History Search

You know you typed `echo qq` a few commands ago, but right now you want an
older line that contains a word you half remember. Pressing Up repeatedly works
only if you know exactly where the command is, and once the 8-entry history
ring loses a line there is no way to find it at all. Typing the command again
defeats the point of history.

A canonical line editor solves this by letting you search the history as you
type. `Ctrl-R` starts an incremental reverse search: the editor shows the most
recent history entry, each printable character narrows the query and re-runs
the match immediately, another `Ctrl-R` walks to an older match, and `Enter`
accepts the found line or `Ctrl-G` cancels back to the draft you were typing.
The key design choice is that searching is a *view*, not an edit: the search
state lives beside the history ring, never overwrites the edit buffer, and
only loads a match into the edit buffer when you accept it.

## Search state beside the edit buffer

`LineDiscipline` already owns the bounded 8-entry history ring from milestone
31. This milestone adds five small fields next to `historyDraftCursor`
(`src/line.nim:105`):

```text
  searchActive       true while Ctrl-R is showing a status line
  searchQuery[256]   canonical UTF-8 bytes typed since Ctrl-R
  searchQueryLen     used bytes in searchQuery
  searchMatchPos     history age (1 = newest) of the current match, 0 = none
  searchScreenCells  display cells currently occupied by the status row
```

`resetSearch()` (`src/line.nim:136`) zeroes those fields without touching
`edit`, `editCursor`, or `historyPos`. It is called from `resetEdit()`
(`src/line.nim:193`), which already runs on submission, Ctrl-C/Ctrl-Z discard,
and history-line loading, and also from `lineSetFlags()` when canonical mode
is left (`src/line.nim:151`). That single reset path means a search can never
leak into the next prompt, a raw-mode switch, or a submitted line.

Because Ctrl-R does not copy the draft anywhere, cancelling needs no restore
step: the draft was never modified. Accepting is the only path that changes the
edit buffer, and it goes through the same `loadEditBytes()` helper used by
Up/Down history recall (`src/line.nim:906`).

## Finding matches in the bounded ring

History entries are stored in a circular byte ring indexed by age, not by raw
array slot. `historyAgeIndex()` computes the slot for an age relative to
`historyNext`, oldest wraps the same way as Up/Down browsing:

```text
  historyNext = slot after newest
  age 1 -> (historyNext + 8 - 1) mod 8   newest entry
  age 2 -> (historyNext + 8 - 2) mod 8   next older
  age 8 -> oldest live entry
```

`historyEntryContains()` (`src/line.nim:783`) asks whether the current query
bytes appear anywhere in an entry as a byte substring. Queries and history
entries are both canonical UTF-8, so a valid UTF-8 byte sequence can only match
at scalar boundaries; there is no separate Unicode normalization or
case-folding step. An empty query matches every entry, which is why the first
Ctrl-R shows the newest history line. `findHistoryMatch()` (`src/line.nim:801`)
walks ages from a starting point until it finds a match or reaches
`historyCount`, returning the matched age or 0 for a failed search.

The command path stays small because the matcher is independent of rendering
and editing:

- `reverseSearch()` (`src/line.nim:854`): on entry, activates search, clears
  the query, and finds the newest match; while active, searches starting at
  `searchMatchPos + 1` and stops if no older match exists. It counts
  `reverseSearches` when a search starts or actually advances.
- `appendSearchQuery()` (`src/line.nim:882`): copies canonical scalar bytes
  into the bounded query, increments `overflows` and leaves the query
  untouched if it would exceed `LineHistorySize`, then re-searches from newest.
- `removeSearchQueryScalar()` (`src/line.nim:896`): Backspace/DEL steps back
  over UTF-8 continuation bytes `10xxxxxx` to the lead byte, so deleting `é`
  removes both bytes of the scalar rather than one byte, then re-searches from
  newest.
- `acceptSearch()` (`src/line.nim:906`) loads the matched history entry into
  `edit` with `loadEditBytes()` (cursor at the end) and leaves history
  browsing; if `searchMatchPos` is 0, the untouched draft remains in `edit`.
- `cancelSearch()` (`src/line.nim:923`) exits search and redraws the existing
  edit buffer; `Ctrl-G` also counts `searchCancels`.

All of this remains proportional to the fixed 8-entry ring and at most 256
bytes per entry. There is no dynamic allocation, no second copy of the edit
line, and no hidden list of matches.

## Drawing a search line on a one-row terminal

The line discipline's echo channel is a flat stream of bytes on a single
terminal row; it has no concept of a separate status bar. So the status is
rendered directly on the row with the same backspace-and-reprint discipline
used for cursor editing. `searchStatusCells()` (`src/line.nim:811`) computes
the display width from the prefix, the query, and the matched entry using
`utf8CellWidth()`, so wide CJK scalars and zero-width combining marks keep the
cursor bookkeeping honest.

The visible text is either:

```text
  (reverse-i-search) '<query>': <match line>
  (failed reverse-i-search) '<query>':
```

`redrawSearchStatus()` (`src/line.nim:841`) emits `searchScreenCells`
backspaces to return to column zero, prints the new status through
`emitSearchStatus()` (`src/line.nim:823`), then blanks any cells left over from
a wider previous line with spaces and backspaces back to the end of the new
status. The function stores the new cell count in `searchScreenCells` for the
next update. On accept or cancel, `redrawLine()` is called with the old status
width as both the old cursor and old line width, so it erases the status and
restores the edit line (moving the cursor back to `editCursor` when accepting
a match changes the draft). On accept, `submitEditLine()` (`src/line.nim:934`)
then echoes the newline and runs the normal submission path.

Search mode also has to keep the existing signal and escape behavior intact.
The printable/control dispatch lives in `handleSearchAsciiByte()`
(`src/line.nim:944`): Ctrl-R, Backspace, Ctrl-G, and Enter are handled above;
Ctrl-C/Ctrl-Z first cancel the search display and then fall through to the
normal signal path, so they still discard the edit line and raise
`leSigInt`/`leSigTstp`. Other C0 controls are ignored. While searching,
`handleEscapeByte()` (`src/line.nim:1062`) consumes escape sequences instead
of running cursor/history commands against the hidden edit line, so an
accidental arrow-key prefix cannot mutate the draft. UTF-8 input reaches the
same query buffer through `processScalar()` (`src/line.nim:1046`), which
validates and canonicalizes scalars before appending them.

## Seeing it work

`src/linetest.nim` adds four per-feature functions that keep each
`LineDiscipline` on its own stack frame. They check exact echo bytes with
`expectRedrawEcho()` and the new `expectRedrawEchoSuffix()` helper:

- `testReverseSearchDisplayAndCancel()` (`src/linetest.nim:837`): entering
  search from a `draft`, repeated Ctrl-R over three history entries, oldest
  no-op, Ctrl-G restoring `draft` with exact cell redraw, and the draft still
  submitting normally afterward;
- `testReverseSearchQueryAndFailure()` (`src/linetest.nim:872`): narrowing
  from `ec` to `echo`, advancing to the older `echo one`, exhausting repeats,
  the failed-search prefix, and Enter on a failed search submitting the
  unchanged draft;
- `testReverseSearchUtf8Accept()` (`src/linetest.nim:908`): matching `café`,
  typing `é` as a two-byte scalar in the query, Backspace removing the whole
  scalar, and Enter accepting and submitting the matched history entry;
- `testReverseSearchBoundsAndSignals()` (`src/linetest.nim:935`): empty
  history display/cancel, query capacity overflow at `LineHistorySize`,
  Ctrl-C during search raising `leSigInt` after redrawing the draft, and
  leaving canonical mode clearing search state.

The two live COM1 transcripts in `tools/boot/test-tty.sh:252` seed two known
commands and then exercise both endings. The first presses Ctrl-R, types `q`,
and hits Enter:

```text
host sends:  echo qq <NL> echo zz <NL> <Ctrl-R> q <NL>
serial out:  echo qq
             qq
             echo zz
             zz
             (reverse-i-search) '': echo zz
             (\x08) x30
             (reverse-i-search) 'q': echo qq
             (\x08) x31
             echo qq
             (space) x24
             (\x08) x24
             qq
             katana:/>
```

The second types a draft `echo keep`, searches for `zz`, then cancels with
Ctrl-G and submits the restored draft:

```text
host sends:  echo keep <Ctrl-R> z z <Ctrl-G> <NL>
serial out:  echo keep
             (\x08) x9
             (reverse-i-search) '': echo qq
             (\x08) x30
             (reverse-i-search) 'z': echo zz
             (\x08) x31
             (reverse-i-search) 'zz': echo zz
             (\x08) x32
             echo keep
             (space) x23
             (\x08) x23
             keep
             katana:/>
```

Here `(\x08) xN` is the backspace run that returns to column zero before the
next status or restored line; `(space) xN` is tail blanking and the matching
backspaces return to the cursor at the end of the new content. The observed
run was:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary carries the two new counters:

```text
TTY: summary lines=73 erases=7 interrupts=4 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=43 historyRecalls=17 escapesIgnored=6 wordErases=9 tailKills=1 yanks=10 wordMoves=10 wordKills=2 killCoalesces=3 yankPops=12 reverseSearches=9 searchCancels=2
```

The scoped regression commands also passed:

```text
$ just check
...
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 6297 ms
check: build 11298 ms, elf 572 ms, boot 6304 ms, total 18174 ms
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

- pure model: exact status/redraw echo bytes for empty match, repeated older
  matches, typed query narrowing, exhausted repeat no-op, failed display,
  UTF-8 scalar query/backspace, accept-and-submit, failed-search draft submit,
  Ctrl-G restore, empty history, query capacity overflow, Ctrl-C signal during
  search, and raw/canonical round-trip clearing search state;
- live shell: exact COM1 byte transcripts for Ctrl-R query + Enter accepting
  `echo qq` and Ctrl-R + Ctrl-G cancel restoring and submitting `echo keep`,
  with shell output and clean shutdown;
- regression: `just check`, `just test-utf8`, and `just test-console` passed
  alongside `just test-tty`; the build and ELF contract checks all passed.

Not implemented or verified:

- no forward search (`Ctrl-S`), regex or case-insensitive matching, or
  searching while already editing a recalled line beyond saving that line as
  the untouched draft;
- no tab completion, history persistence across reboot, or search history;
- escape sequences during search are consumed rather than interpreted, so
  cursor motion or history keys cannot be used without cancelling first;
- no multi-row wrap-aware redraw; the status still assumes the one-row model.

## Summary

1. `Ctrl-R` enters incremental reverse search over the existing bounded
   history ring without copying or mutating the edit buffer; `findHistoryMatch`
   scans ages newest-to-oldest for byte-substring matches on a canonical UTF-8
   query.
2. Typed scalars extend a bounded query, repeated `Ctrl-R` advances to older
   matches, scalar-aware Backspace edits the query, and the row redraws
   `(reverse-i-search) '<query>': <match>` or its failed form with display-cell
   backspaces and tail blanking.
3. `Enter` accepts and submits either the matched entry or the untouched draft
   on failure; `Ctrl-G` cancels back to the draft; `Ctrl-C`/`Ctrl-Z` cancel the
   display and still signal; `reverseSearches` and `searchCancels` audit the
   path. Model and live COM1 tests plus regressions cover it.

## Things to try

- Start at a prompt holding `echo keep`, press `Ctrl-R`, press it twice, then
  press `Ctrl-G`. Why does `echo keep` reappear exactly even though the search
  never copied it anywhere?
- Seed two history entries that both contain `e`, press `Ctrl-R` then `e`, and
  press `Ctrl-R` repeatedly. Which history age is displayed first, and what
  happens when you pass the oldest match?
- Type `é` as a query character in search mode and press Backspace once. How
  many query bytes disappear, and what would the status look like if you had
  removed only the final continuation byte?
- Fill the query to 256 bytes and type one more character. Which audit counter
  increases, and why does the status row stay unchanged?
