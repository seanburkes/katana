# 31. Canonical Cursor Editing and Command History

You type `echo ac`, realize you forgot the `b`, press Left, type `b`, press End,
type `d`, and hit Enter. The shell should run `echo abcd`. On a real terminal
the Left key sends the three bytes `ESC [ D`; End sends `ESC [ F`. After
milestone 30 the canonical line discipline still treated every byte outside
ASCII printing and a few control keys as noise. ESC was an ignored C0 control,
so `[` and `D` were then inserted as ordinary text. Pressing Left at the prompt
literally typed `[D` into your command.

The same problem appears when you press Up expecting the previous command. Up
sends `ESC [ A`; without an input escape parser and a history buffer there is
nothing to recall. This milestone answers two related questions: how does a
line discipline keep an editing cursor inside a UTF-8 line and repaint the row
with only backspaces and bytes, and how does a small fixed ring of previous
lines feed that same editor without breaking its scalar/width bookkeeping?

## Reading arrow keys as terminal input

The canonical input path is still the pure state machine in `src/line.nim`.
The escape parser is a second small state machine beside the UTF-8 decoder
(`EscState` at `src/line.nim:57`):

```text
  ground ---- ESC (0x1B) ----> esc
    ^                           |
    |                           +-- '[' ----------> csi
    |                           |
    |                           +-- anything else -> escapesIgnored++,
    |                                               replay that byte
    |
    +---- final byte A/B/C/D/H/F/~ (with 1/3/4/7/8) --- dispatch edit key
          csi -- non-control parameter digit --> accumulate bounded param
          csi -- control or non-ASCII byte ---> escapesIgnored++,
                                                 cancel and replay byte
          csi -- unknown final byte ---------> escapesIgnored++, discard
```

`handleEscapeByte()` (`src/line.nim:518`) runs before the UTF-8 decoder in
`lineFeed()` (`src/line.nim:599`). Supported sequences are `A`/`B` for Up/Down
history, `C`/`D` for Right/Left, `H`/`F` for Home/End, and the tilde forms
`1~`/`7~` Home, `4~`/`8~` End, and `3~` Delete. Parameter bytes are accumulated
only up to a small bound; overflow or unsupported sequences consume their
final byte, increment `escapesIgnored`, and never copy `[2J` or `?25h` into the
line.

The recovery rules matter as much as the happy path. If you press ESC and then
a printable key, the parser discards the lone ESC, counts it, and replays the
printable key through the normal path. If a control byte such as Enter or
Ctrl-C arrives in the middle of a partial CSI, the parser cancels, counts the
abandoned sequence, and replays the control byte so the prompt cannot wedge.
Leaving canonical mode in `lineSetFlags()` resets both the UTF-8 decoder and
the escape parser, so a partial sequence typed before `TCSETATTR` to raw mode
cannot combine with bytes after returning to canonical mode.

## Editing at a scalar cursor

Milestone 30 already stored each scalar as a record beside the byte buffer:

```text
  edit bytes:   [ e ][ c ][ h ][ o ][   ][ a ][ c ]
  editScalars:  {start=0,len=1,width=1}
                {start=1,len=1,width=1}
                ...
                {start=5,len=1,width=1}
                {start=6,len=1,width=1}
  editCursor = 7 (end), editCells = 7
```

`LineDiscipline` (`src/line.nim:62`) now adds `editCursor`, a scalar index in
`0..editCount`. `cursorCells()` sums the widths of the records before the
cursor, so moving one scalar left across `中` crosses two columns while moving
across a combining mark crosses zero. Left/Right/Home/End clamp at the ends and
do nothing at a boundary; each real move increments `cursorMoves`.

Mid-line insertion in `insertScalarAt()` (`src/line.nim:174`) computes the
byte offset of the cursor's scalar, shifts the tail bytes right by the new
scalar's encoded length, shifts scalar records right, and adds the encoded
length to each shifted record's `start` before inserting the new record.
`removeScalarAt()` (`src/line.nim:210`) is the inverse: it shifts the tail
bytes left and subtracts the removed byte length from every later record's
`start`; deleting the scalar before the cursor also decrements `editCursor`.
Capacity still reserves one byte for the final newline and rejects a complete
scalar rather than storing half of one, exactly as milestone 30 required.

Backspace removes the scalar before the cursor; Delete (`ESC [ 3 ~`,
`deleteAtCursor()` at `src/line.nim:279`) removes the scalar at the cursor and
leaves the cursor in place. Both count toward `audit.erases`. Ctrl-U clears the
whole line from any cursor position and returns the cursor to column zero.

## Repainting without an API for absolute columns

The line discipline does not know the terminal's column number and does not
want to emit arbitrary cursor-addressing CSI. It only needs to repaint the row
it started on. At end-of-line, typing and Backspace keep the compact echo from
milestone 30: a printable scalar echoes its own bytes, and Backspace sets
`eraseBackspaces = width` so `src/tty.nim` emits `\b \b` per cell. That keeps
the existing live transcript and the fast path small.

Everything else uses `redrawLine()` (`src/line.nim:156`). Before the mutation
the line operations capture `oldCursorCells` and `oldCells`; after mutating
they know the new `editCells` and `cursorCells()`. The redraw is a fixed
sequence:

```text
  1. emit '\b' * oldCursorCells          (go to column 0 of the edit line)
  2. emit the new line's exact UTF-8 bytes
  3. emit ' ' * (max(oldCells, newCells) - newCells)  (blank removed tail)
  4. emit '\b' * (max(oldCells, newCells) - newCursorCells)
```

For `echo ac`, Left, `b` in the middle, the serial mirror sees:

```text
  echo ac
  \x08 x7  echo ac  \x08 x1          (Left: cursor now after 'a')
  \x08 x6  echo abc \x08 x1          ('b' inserted before 'c', cursor after 'b')
```

The first seven backspaces move from column 7 back to column 0; reprinting the
whole line leaves the cursor at column 7; one more backspace puts it at column
6. Deleting `X` from `echo abXc` with the cursor before `c` prints the shorter
line, one space to erase the old trailing cell, and backspaces to the new
cursor column. Wide scalars affect step 1 and step 4 because those counts are
display cells, not bytes or scalars.

Worst-case redraw for a 255-byte line fits in 1024 echo bytes, so
`LineEchoMax` was raised from 4 to 1024 (`src/line.nim:21`) and
`LineFeedResult.echo` carries the whole redraw. `src/tty.nim` drains it through
the existing trap-return echo path; its ring was enlarged from 1024 to 4096
bytes (`TtyEchoRingSize` at `src/tty.nim:23`) so a full redraw plus queued
bytes does not overflow between traps. The assumptions are visible: the redraw
uses backspaces only, so it assumes the edit line fits on the terminal row it
started on. Multi-row wrap-aware editing is deliberately left out of this
slice.

## A bounded history ring

History lives inside the same `LineDiscipline`, so it needs no heap and no
per-process allocation. The ring has `LineHistoryEntries = 8` entries of
`LineHistorySize = 256` bytes each (`src/line.nim:22`). When a line is
submitted, `flushEditLine()` (`src/line.nim:416`) copies the non-empty edit
bytes into the ring via `pushHistory()` (`src/line.nim:342`) before resetting
the editor. The ring uses `historyNext` as the next write slot and
`historyCount` as the number of valid entries; when full, the next submitted
line overwrites the oldest slot.

Browsing is expressed as a distance from the newest entry:

```text
  historyPos = 0              live edit line (no browsing)
  historyPos = 1              newest submitted line
  historyPos = historyCount   oldest retained line

  first Up:  save current edit bytes + cursor as historyDraft, load pos 1
  next Up:   load pos + 1, stop silently at oldest
  Down:      load pos - 1
  last Down: restore historyDraft and its cursor, return to pos 0
```

`historyPrevious()` and `historyNext()` (`src/line.nim:367` and `:393`) capture
the old line metrics and call `redrawLine()` after loading, so recalling a
longer line blanks the old suffix and recalling a shorter one leaves the cursor
where the refreshed row expects it. Loading a history entry does not simply
memcpy the bytes into the edit buffer: `loadEditBytes()` decodes them again and
rebuilds the scalar/width records, so Left/Right/Delete and redraw widths work
on a recalled UTF-8 line just like freshly typed text. A recalled line starts
with the cursor at its end, and the history audit counter increments once per
actual recall. Editing a recalled line calls `leaveHistory()` and clears the
browsing position; pressing Up again then saves the edited line as the new
draft. Ctrl-C, Ctrl-Z, and submission clear browsing, while the ring entries
themselves survive until the next `lineInit()`.

## Seeing it work

`src/linetest.nim` adds two pure model suites: `testCursorEditing()`
(`src/linetest.nim:216`) checks compact versus redraw echo, mid-line
insert/Backspace/Delete, Home/End including the tilde forms, wide-scalar cursor
widths, mid-line Ctrl-U, lone/unsupported/truncated CSI recovery, and raw-mode
parser reset. `testHistory()` (`src/linetest.nim:352`) checks newest-first
Up/Down, draft save/restore, silent boundaries, editing after recall, recalled
UTF-8 cursor edits, and the eight-entry ring wrap.

The live part of `tools/boot/test-tty.sh` drives the normal shell over COM1
with the new keys. Host-sent payloads and observed serial output (backspace
bytes spelled out):

```text
host sends:  echo ac <ESC [ D> b <ESC [ F> d <NL>
serial out:  echo ac
             \x08 x7  echo ac
             \x08 x7  echo abc
             \x08 x8  echo abcd
             abcd
             katana:/>

host sends:  echo abXc <ESC [ D> <DEL> <NL>
serial out:  echo abXc
             \x08 x9  echo abXc
             \x08 x9  echo abc <space>
             \x08 x2  <NL>
             abc
             katana:/>

host sends:  echo one <NL>
             echo two <NL>
             echo dr <ESC [ A> <ESC [ B> <NL>
             <ESC [ A> <NL>
serial out:  echo one\none\nkatana:/>
             echo two\ntwo\nkatana:/>
             echo dr
             \x08 x7  echo two
             \x08 x8  echo dr <space>
             \x08 x1  <NL>
             dr\nkatana:/>
             echo dr\ndr\nkatana:/>
```

The `\x1b[D`/`\x1b[A` escape bytes are consumed by the parser and not echoed;
only the resulting redraw is mirrored to COM1. The Up scan shows the newest
submitted line at that moment (`echo two`), Down restores the draft `echo dr`,
Enter submits and records that draft, and the final Up recalls `echo dr` and
runs it.

Observed results:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary now includes the new audit counters:

```text
TTY: summary lines=31 erases=7 interrupts=3 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=14 historyRecalls=16 escapesIgnored=6
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- pure model: exact echo bytes and cooked lines for Left/Right/Home/End
  (including `1~`/`4~`/`7~`/`8~`), mid-line insertion, Backspace and Delete,
  wide-scalar cursor column redraws, mid-line Ctrl-U, end-of-line compact
  echo/erase unchanged, lone ESC replay, ignored `ESC[2J`/`ESC[?25h`, truncated
  CSI before Enter/Ctrl-C, overflowed parameter, and raw-mode parser reset;
- history model: non-empty line recording, newest-first Up/Down, saved draft
  and cursor restoration, silent boundary Up/Down, editing a recalled line
  leaving browse mode, UTF-8 scalar rebuild on recall, and newest-8 ring wrap;
- live shell: the exact COM1 transcript above, existing UTF-8 editing,
  Ctrl-C/Ctrl-D, raw-mode and ttyprobe cases unchanged, clean `exit`, and no
  failure diagnostics;
- regression: `just check`, `just test-console`, `just test-terminal`,
  `just test-utf8`, and `just test-tty` all passed.

Not implemented or verified:

- no multi-row wrap-aware redraw: the editor assumes the edit line fits on one
  terminal row;
- no word erase (`Ctrl-W`), kill-to-end (`Ctrl-K`), incremental search
  (`Ctrl-R`), tab completion, or persistent history across reboot;
- no grapheme-cluster segmentation: combining marks remain separate width-0
  scalars for cursor movement and redraw;
- raw mode remains byte-exact passthrough; the shell still receives and prints
  the submitted line verbatim.

## Summary

1. `src/line.nim` now tracks a scalar-index edit cursor with mid-line insertion
   and deletion that keeps byte starts, scalar lengths, and display widths
   consistent.
2. A bounded canonical escape parser consumes `ESC [ A/B/C/D/H/F` and
   `ESC [ 1/3/4/7/8 ~` edit keys, counts ignored sequences, and replays control
   bytes so Enter/Ctrl-C never wedge; end-of-line echo stays compact while
   cursor edits use a bounded full-row backspace redraw.
3. A fixed eight-entry history ring records submitted lines, browses
   newest-first with draft preservation, and rebuilds UTF-8 scalar records on
   recall; the echo ring grew to 4096 bytes, and the new audit counters and
   tests cover model and live COM1 behavior.

## Things to try

- Press Up twice, Down once, then type a character and press Down. Which line
  is restored, and why does the edited recalled line no longer have a draft to
  return to?
- Move Left across `中`, then press Delete. How many `\x08` bytes precede the
  reprinted line, and how many follow the line? Which two width sums produce
  those counts?
- Send `ESC [ 9 ~` at the prompt, then type `x` and Enter. What does
  `escapesIgnored` report, and why does Enter still submit `x` after a
  truncated CSI?
- Set `LineHistoryEntries` to 2 and rerun the model's ring test. Which history
  position must become a silent no-op, and which old entry is gone first?
