# 32. Word Erase, Kill, and Yank in the Line Editor

Suppose you type `echo one two`, remember you meant `echo one three`, and press
Ctrl-W. The shell should erase `two`, not the whole line. Later you paste or
retype a long path, realize you want none of it, press Ctrl-U to kill back to
the start of the line, then decide you did want it after all and press Ctrl-Y
to put it back. Those four keys are the everyday editing commands of a Unix
canonical line discipline: erase a word, kill a prefix, kill a suffix, and
yank the last kill.

After milestone 31 the editor had a scalar cursor, history, and bounded
redraw, but its only line-wide command was Ctrl-U, which cleared the entire
line from any cursor position. Ctrl-W, Ctrl-K, and Ctrl-Y were ignored C0
bytes, and there was no way to recover text after deleting it. This milestone
adds whitespace-delimited word erase, prefix and suffix kills into one bounded
last-kill buffer, all-or-nothing yank insertion at the cursor, and the familiar
Ctrl-A/E/B/F cursor-motion aliases.

## Words are scalar runs, not byte runs

A word boundary in the editor is computed from Unicode scalars, not from UTF-8
bytes or screen cells. `EditScalar` (`src/line.nim:55`) now stores the scalar's
`codepoint` alongside its byte `start`, byte `length`, and display `width`.
Encoding one scalar on input already produced the codepoint, so keeping it
costs one field and lets Ctrl-W walk backwards without re-decoding the edit
buffer.

`isSpaceScalar()` (`src/line.nim:246`) treats ASCII space/tab/newline and the
common Unicode spaces (`U+00A0`, `U+3000`) as whitespace; every other scalar
is part of a word. `eraseWordBeforeCursor()` (`src/line.nim:293`) scans
backward from the cursor:

```text
  edit:   e c h o ' ' h e l l o ' ' w o r l d
  cursor:                                      ^  (end)
  Ctrl-W step 1: skip trailing word scalars backwards until whitespace
                 -> start at 'w'
  range killed:  [start('w'), cursor) = "world"

  second Ctrl-W:
  edit:   e c h o ' ' h e l l o ' '
  cursor:                              ^
  Ctrl-W step 1: skip whitespace -> start before the trailing space
  Ctrl-W step 2: skip non-whitespace -> start at 'h'
  range killed:  [start('h'), cursor) = "hello "
```

Because the range is expressed in scalar indices, a word containing `中`
removes the full two-cell scalar and reports `eraseBackspaces` equal to its
display width. Combining marks remain separate width-0 scalars as before, so
they travel with the word run they are part of.

## One shared kill path

All three kill commands are really the same operation on a scalar range
`[startIdx, endIdx)`:

| Key | Range | Captured text (examples) |
| :--- | :--- | :--- |
| Ctrl-W (`0x17`) | word start to cursor | `world`, then `hello ` |
| Ctrl-U (`0x15`) | `0` to cursor (prefix) | `ab` from `abcdef` with cursor before `c` |
| Ctrl-K (`0x0B`) | cursor to `editCount` (suffix) | `ef` from `abcdef` with cursor before `e` |

`captureKillRange()` (`src/line.nim:250`) walks the scalar records in range
order and copies their exact UTF-8 bytes into the fixed
`killBuf: array[LineHistorySize, uint8]` (`src/line.nim:87`), replacing the
previous contents and setting `killBufLen`. It captures before any removal so
the byte positions are still valid. `removeRange()` (`src/line.nim:265`) then
calls `removeScalarAt()` once per scalar at `startIdx`; each call shifts the
remaining bytes and scalar records left and adjusts byte starts, widths, and
the cursor exactly as a Backspace or Delete would. Removing scalars before the
cursor decrements the cursor, while removing scalars at the cursor leaves it in
place, so:

- Ctrl-W leaves the cursor at the start of the erased word;
- Ctrl-U leaves the cursor at column zero with the suffix still in place;
- Ctrl-K leaves the cursor at the same index, now at the end of the shortened
  line.

`applyKill()` (`src/line.nim:275`) owns the common bookkeeping: it checks the
range, leaves history browse mode, captures the killed bytes, removes the
range, and chooses the echo path. If the cursor was at the end of the line and
the kill removes a suffix ending there, it uses the compact
`eraseBackspaces = killedCells` path introduced in milestone 30, which
`src/tty.nim` renders as `\b \b` per cell. That covers Ctrl-W at the end and
Ctrl-U at the end; the existing live transcript for Ctrl-U at the end is
therefore unchanged even though Ctrl-U now means "kill to start" when the
cursor is in the middle. Mid-line word erase, prefix kills, and suffix kills
use `redrawLine()` from milestone 31 to move back to column zero, reprint the
shorter line, blank removed tail cells, and place the cursor at its new column.

The kill buffer is one flat array of at most 255 bytes, because no edit line
can contain more than that; `lineInit()` zeros it, and it otherwise survives
submission and Ctrl-C/Ctrl-Z. There is no kill ring, no coalescing of
consecutive kills, and no yank rotation in this slice: every new kill simply
replaces the last one.

## Yanking without splitting a scalar

Ctrl-Y (`0x19`) calls `yank()` (`src/line.nim:361`), which copies the kill
buffer to a temporary array and hands it to `insertTextAtCursor()`
(`src/line.nim:323`). A yanked buffer can contain several UTF-8 scalars and
can be inserted into a line that already has a prefix and suffix, so the
operation has to solve two problems at once: decoding the stored bytes back
into scalar records and never overflowing the line halfway through.

`insertTextAtCursor()` first walks the kill buffer with a temporary
`Utf8Decoder` to count how many scalars and bytes it contains. The capacity
check is all-or-nothing:

```text
  reject if editLen + killedBytes + 1 (newline) > LineEditSize
         or editCount + killedScalars         > LineEditSize
```

When either bound fails, `audit.overflows` increments and nothing is inserted,
echoed, or counted as a yank. When it fits, the function records the old
cursor and cell metrics, leaves history browsing, decodes the buffer again,
and calls `insertScalarAt()` at the cursor for each scalar. Each insertion
shifts existing records right and advances the cursor, so the final cursor
sits immediately after the yanked text, and a single `redrawLine()` repaints
the result. Insertion does not add to `bytesIn`, which stays a count of raw
input bytes accepted from the terminal; instead the audit tracks `yanks`.

The remaining control-key aliases are simple calls into existing cursor
motion: Ctrl-A (`0x01`) is Home, Ctrl-B (`0x02`) is Left, Ctrl-E (`0x05`) is
End, and Ctrl-F (`0x06`) is Right. They go through `moveCursorTo()` like the
CSI keys, so they emit the same bounded redraw and increment `cursorMoves`
only when the cursor actually moves. `processAsciiByte()`
(`src/line.nim:569`) dispatches all of these before the ordinary control
handling.

## Seeing it work

`testKillAndYank()` (`src/linetest.nim:441`) is a pure model suite covering:

- Ctrl-W at the end (`world` then `hello `) with compact erase counts and
  Ctrl-W mid-line with a suffix and redraw echo;
- a wide-scalar word erasing its full four-cell width (`A中B`);
- Ctrl-K removing a suffix and Ctrl-Y restoring it at the end;
- Ctrl-U removing only the prefix, leaving the suffix, then Ctrl-Y inserting
  the saved prefix at the start and again in the middle;
- Ctrl-A/E/B/F redraw bytes and moved cursor;
- a kill during history browsing leaving browse mode;
- empty kill-buffer Ctrl-Y as a no-op and a full-line overflow rejecting an
  entire five-byte yank without inserting or echoing any of it.

The live COM1 section of `tools/boot/test-tty.sh` adds two commands. Host-sent
payloads and observed serial output (backspace groups spelled out):

```text
host sends:  echo one two <Ctrl-W> three <NL>
serial out:  echo one two
             (\x08 \x08) x3
             three
             one three
             katana:/>

host sends:  echo oops <Ctrl-U> <Ctrl-Y> <NL>
serial out:  echo oops
             (\x08 \x08) x9
             echo oops
             oops
             katana:/>
```

The first line uses compact word erase: `two` occupies three cells, so the
terminal receives three `\b \b` pairs before `three` is typed. The second
line kills the whole command with Ctrl-U at the end, then Ctrl-Y repaints the
killed `echo oops` at the empty prompt; Enter runs it and the shell prints
`oops`.

Observed results:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary now includes the word/kill/yank audit counters:

```text
TTY: summary lines=39 erases=7 interrupts=3 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=29 historyRecalls=17 escapesIgnored=6 wordErases=5 tailKills=1 yanks=3
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- pure model: exact compact/redraw echo bytes and cooked lines for Ctrl-W at
  end and mid-line, multiple Ctrl-W words, wide-scalar word erase, Ctrl-U
  prefix kill vs end compact kill, Ctrl-K suffix redraw, Ctrl-Y insertion at
  start/middle/end, kill-buffer persistence across submission, empty-buffer
  yank no-op, full all-or-nothing overflow rejection, Ctrl-A/B/E/F motion, and
  history-browse clearing on kill;
- live shell: exact COM1 transcript for the pre-existing canonical, UTF-8,
  cursor-editing, and history cases plus Ctrl-W word replacement and Ctrl-U/
  Ctrl-Y kill-and-yank, clean `exit`, and no failure diagnostics;
- regression: `just check`, `just test-console`, `just test-terminal`,
  `just test-utf8`, and `just test-tty` all passed.

Not implemented or verified:

- no multi-entry kill ring, consecutive-kill coalescing, or `Alt-Y` rotation;
- no word-wise cursor motion/selection, incremental search, tab completion, or
  persistent history/kill buffer across reboot;
- no grapheme-cluster segmentation: combining marks remain separate scalars
  and word classification is whitespace-delimited;
- no multi-row wrap-aware redraw; the editor assumes the edit line fits on one
  terminal row, and raw mode stays byte-exact passthrough.

## Summary

1. `src/line.nim` stores each scalar's codepoint and adds a single bounded
   kill buffer shared by Ctrl-W, Ctrl-U, and Ctrl-K.
2. Ctrl-W erases a whitespace-delimited word before the cursor; Ctrl-U kills
   the prefix to the cursor, Ctrl-K kills the suffix from the cursor, and both
   capture exact UTF-8 bytes into the kill buffer; compact end-of-line erase
   is preserved while mid-line kills use bounded redraw.
3. Ctrl-Y inserts the kill buffer at the cursor by rebuilding scalar/width
   records and rejecting the whole yank on capacity overflow; Ctrl-A/B/E/F
   alias the existing cursor motion, and new audit counters plus model/live
   tests prove the whole path.

## Things to try

- Type `one two three`, press Ctrl-W twice, then Ctrl-Y twice. Which bytes are
  in the kill buffer after the second Ctrl-W, and where does the second yank
  land?
- Put the cursor in the middle of `abcdef`, press Ctrl-U, then type `x`.
  Which part of the line survived Ctrl-U, and why is the cursor before it?
- Add a word containing `A中B` and a combining mark, press Ctrl-W, and check
  `wordErases` and `eraseBackspaces`. Which width sum produces the erase count?
- Fill a line to 252 ASCII bytes, create a five-byte kill buffer, and press
  Ctrl-Y. What happens to `overflows` and `yanks`, and why is no partial text
  left in the line?
