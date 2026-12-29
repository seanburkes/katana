# 36. Bracketed Paste in the Line Editor

Suppose you copy two lines of text into your terminal's paste buffer and press
paste. A terminal without bracketed paste has no way to tell the shell which
bytes came from the paste and which you typed. The line discipline sees an
ordinary stream of bytes, so the first pasted newline immediately submits a
partial command, a pasted `Ctrl-C` raises SIGINT, and a pasted escape sequence
can move the cursor or trigger history search. The result is unpredictable at
best and dangerous at worst.

Bracketed paste gives the terminal application a way to frame a paste. When
the application enables the mode, the terminal wraps pasted bytes in
`ESC [ 200 ~` at the start and `ESC [ 201 ~` at the end. Everything between
those markers is data, not keystrokes. Katana already parses and stores the
`?2004h/l` terminal mode and has a pure `encodeBracketedPaste` encoder from
milestone 28; this milestone teaches the *line discipline* to honor the
markers and insert the pasted text literally.

## Paste state beside the edit buffer

The key design choice is the same one that made history search safe: do not
mutate the edit line while interpreting input. Capture pasted bytes in a
separate bounded buffer, sanitize them there, and commit them at the cursor
only when the closing marker arrives.

`LineDiscipline` gains five fields (`src/line.nim:120`):

```text
  pasteActive     true between the start and end markers
  pasteBuf[256]   sanitized paste content, one LineEditSize buffer
  pasteLen        used bytes in pasteBuf
  pasteOverflow   true once a paste exceeds the buffer bound
  pasteMarkerPos  prefix progress while matching the closing marker
```

`resetPaste()` (`src/line.nim:158`) clears all four pieces of transient state.
It runs from `lineSetFlags()` when canonical mode is left, just like the UTF-8
decoder, escape parser, and incremental-search reset. An incomplete paste
therefore cannot leak into raw mode or into the next canonical session. The
audit object also gains three counters (`src/line.nim:75`): `pastes` counts
completed paste operations, `pasteBytes` counts bytes actually inserted into
the edit line, and `pasteDrops` counts control or invalid bytes discarded
during capture.

## Recognizing the markers

The normal escape parser already ends CSI sequences on `~` and parses up to
two numeric parameters. `CSI 200~` arrives as final `~` with parameter `200`,
so the `~` case in `handleEscapeByte()` (`src/line.nim:1348`) simply calls
`startPaste()` when that exact sequence appears. The command is not recognized
while incrementally searching, because the search parser intentionally
consumes escape sequences without interpreting them.

The closing marker is the subtle part. Once the line discipline is inside a
paste, it cannot run the normal escape parser: an `ESC` in the pasted text is
literal data and must not start a CSI sequence. Yet the editor still has to
find the exact six bytes `ESC [ 2 0 1 ~` to leave capture. `handlePasteByte()`
(`src/line.nim:1101`) tracks a prefix of that marker in `pasteMarkerPos`.
Bytes that match advance the position; when the last `~` matches, capture
finishes. If a byte mismatches the expected marker byte, the partial prefix is
flushed through the paste sanitizer as ordinary pasted bytes and matching
starts over with the current byte. That is why pasted content such as
`a ESC [ 2 0 x` does not wedge paste mode forever: the stray `ESC` is dropped
as a control byte, the literal `[20` is retained, and the `x` is kept normally.

## What pasted bytes mean inside the markers

Inside the markers every byte is data, but a canonical line editor is
single-line and bounded. The capture path applies three rules before buffering
a byte:

```text
  printable ASCII 0x20..0x7E     keep the byte literally
  CR (13), LF (10), TAB (9)      become one space each
  other C0/DEL and invalid UTF-8 drop and count in pasteDrops
```

`pasteAsciiData()` (`src/line.nim:1050`) applies the ASCII rules, while
`appendPasteScalar()` (`src/line.nim:1058`) validates decoded Unicode scalars
and encodes non-C1 scalars back into the buffer. Because the marker matcher
runs before normal command dispatch, a pasted Enter, Backspace, Ctrl-C, Ctrl-Z,
Ctrl-R, Ctrl-S, or escape sequence never submits a line, edits, signals, or
opens search. CR/LF/TAB becoming a space is a deliberate single-row
normalization: pasted lines become words on one editable line instead of
multiple commands. Wide and combining UTF-8 scalars are preserved as their
original bytes; display width is reconstructed when the buffer is committed.

## Committing at the closing marker

Nothing is echoed while a paste is in flight. On the closing marker,
`finishPaste()` (`src/line.nim:1085`) clears the active flag, increments
`pastes`, and either discards an overflowed paste or calls the existing
`insertTextAtCursor()` helper with the sanitized buffer. That helper already
knows how to count scalars, break history browsing, rebuild the per-scalar
records, and emit one bounded display-cell redraw. For an empty line the echo
is simply the pasted text; for a mid-line paste it backspaces to column zero,
prints the new line, and returns the cursor to the new position. After the
closing marker, normal input resumes, so a separate Enter submits the line and
the usual history/newline/cooked audits advance.

The bounded buffer gives atomic overflow behavior. Up to `LineEditSize` (256)
sanitized bytes can accumulate; the 257th byte sets `pasteOverflow` and
increments `overflows` once. The destination insertion may also reject the
paste if the line is already too full. Either way the whole paste is rejected
with no partial edit, and `pasteDrops` records the bytes discarded after the
bound was hit. Empty marker pairs are accepted no-ops, and a paste that is
interrupted by a raw-mode switch is simply discarded.

## Model tests and a live COM1 transcript

`src/linetest.nim` adds three model tests (`src/linetest.nim:1126`):

- `testBracketedPasteBasic()` checks that the start marker echoes nothing,
  captures `echo first\nsecond\tthird` with Ctrl-C and DEL dropped as two
  `pasteDrops`, commits exactly `echo first second third` on the end marker
  with `pastes=1` and `pasteBytes=23`, and only then submits on a separate
  newline without signalling;
- `testBracketedPasteMidlineAndUtf8()` pastes ` X café中` after `pre`, checks
  the exact scalar-aware redraw and UTF-8 bytes, verifies wide-character
  Backspace returns two erased cells, and inserts `XY` between `a` and `b` for
  the mid-line redraw;
- `testBracketedPasteBoundsAndReset()` covers empty paste, the mismatched
  closing-prefix flush (`a ESC[20 x` becomes `a[20x` with one dropped ESC),
  ignored Ctrl-C/Ctrl-Z/Ctrl-R/Ctrl-S/DEL inside paste, over-capacity atomic
  rejection, and raw/canonical round-trip clearing an incomplete paste.

The live shell test in `tools/boot/test-tty.sh:288` sends a bracketed paste
containing a newline, Ctrl-C, and UTF-8, followed by a separate Enter:

```text
host sends:  ESC[200~ e c h o SPACE p a s t e d NL c a f C3 A9 C-c ESC[201~ NL
serial out:  echo pasted café
             pasted café
             katana:/> 
```

The pasted newline became a space, the pasted Ctrl-C was dropped instead of
raising SIGINT, and `café` survived as UTF-8 bytes in the edit line. The
closing marker produced one redraw of that line; the later Enter echoed a
newline and the shell ran `echo pasted café` normally.

The observed scoped test run was:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary now carries the paste counters after `searchCancels`:

```text
TTY: summary lines=94 erases=8 interrupts=5 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=44 historyRecalls=17 escapesIgnored=6 wordErases=9 tailKills=1 yanks=10 wordMoves=10 wordKills=2 killCoalesces=3 yankPops=12 reverseSearches=10 forwardSearches=9 searchCancels=4 pastes=7 pasteBytes=43 pasteDrops=12
```

The scoped regression commands also passed:

```text
$ just check
...
smoke: KATANA: BOOT OK (once) from build/serial-smoke.bin in 6289 ms
check: build 11965 ms, elf 610 ms, boot 6296 ms, total 18871 ms
$ just test-query
  ok    live: /bin/queryprobe raw stream, DSR/CPR/DA replies, input modes, blank cells (build/serial-query.bin)
query: all variants passed
$ just test-console
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once (build/serial-console-0.bin)
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once (build/serial-console-1.bin)
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once (build/serial-console-2.bin)
console: all variants passed
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- pure model: exact no-echo capture and single-redraw commit for end and
  mid-line insertion, newline/tab normalization, dropped controls without
  signals/search/lines, UTF-8 and wide-character insertion plus wide
  Backspace, closing-marker prefix mismatch recovery, exact paste byte/drop
  audits, empty paste, over-capacity atomic rejection with `overflows`, and
  raw/canonical reset; the summary counters matched the expected model;
- live shell: exact COM1 transcript for a bracketed paste containing a newline,
  Ctrl-C, and UTF-8 bytes committed as one command line and submitted only by
  the later Enter, with matching shell output and clean exit;
- regression: `just check`, `just test-query`, and `just test-console` passed
  alongside `just test-tty`; ELF contract checks and boot smoke passed.

Not implemented or verified:

- `/bin/init` does not yet emit `CSI ?2004h`/`CSI ?2004l` to advertise the
  mode to a terminal; the line discipline accepts markers whenever they arrive,
  and the live test injects them directly over COM1;
- no mouse or clipboard input source, no paste undo, no multi-line edit buffer,
  and no paste handling while incremental search is active (search escape
  sequences remain ignored);
- no multi-row wrap-aware redraw or shell status indicator; pasted CR/LF/TAB
  are normalized one-for-one to spaces and no evaluation of pasted text occurs.

## Summary

1. `CSI 200~` enters a bounded paste-capture state; printable ASCII and
   validated non-C1 UTF-8 accumulate literally with CR/LF/TAB mapped to spaces
   and other controls/invalid bytes dropped into `pasteDrops`, so pasted
   Enter/Ctrl-C/search/escape bytes never act as commands.
2. `CSI 201~` is matched through a resettable prefix matcher; mismatches flush
   the partial prefix as literal paste data, and the end marker commits the
   whole buffer through the existing UTF-8 insertion/redraw path with
   `pastes`/`pasteBytes` audits and atomic overflow rejection.
3. Model and live COM1 tests verify literal multi-line/control/UTF-8 paste as
   one editable line and clean submission, alongside `just check`,
   `just test-query`, and `just test-console`.

## Things to try

- Send `ESC[200~echo a\nb ESC[201~` without a following Enter. What does the
  screen show, and why does the line stay editable until the next newline?
- Put the cursor in the middle of `abcd`, paste `XY`, and count the backspaces
  and replay bytes in the redraw. Which scalar represents the cursor column?
- Send an incomplete `ESC[20` inside a paste followed by `z`, then close the
  paste. Which bytes are dropped, which become literal text, and why is none
  of it treated as a CSI sequence?
- Paste 255 bytes into an empty line, then paste 256. Which one commits, which
  one increments `overflows`, and how does the newline reserve affect the
  boundary?
