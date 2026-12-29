# 30. UTF-8-Aware Canonical Line Discipline

A shell prompt is a line editor, even when it is only the kernel's canonical
line discipline. You type `echo café` and the terminal should echo the bytes
as you type, buffer them until Enter, and hand the shell one complete line.
Then you type a wide character like `中` and press Backspace: the character
must disappear completely, not leave a stray half-cell or a broken byte of
its UTF-8 encoding. Type a combining mark after `e` and press Backspace: the
mark is one scalar in the input bytes, but it occupied zero cells on screen,
so deleting it should not erase the `e` underneath. Finally, if a malformed
byte arrives mid-sequence, the terminal must not let that partial sequence
swallow the Enter key that follows.

That is the crux of this milestone. Milestone 29 taught the console output
path to render UTF-8 and wide scalars, but `src/line.nim` still treated each
input byte as one editable character, ignored every byte outside ASCII, and
erased one cell per Backspace. We add incremental UTF-8 decoding, per-scalar
edit records with byte length and display width, exact-byte echo, width-aware
Backspace/Ctrl-U counts, malformed-sequence recovery, and a `utf8Encode`
helper for canonical stored bytes. Raw mode remains a byte-for-byte passthrough.

## Decoding input a byte at a time

The line discipline is fed one byte per call from the input IRQ hook. A UTF-8
scalar can be two, three, or four bytes, so `LineDiscipline`
(`src/line.nim:52`) owns a `Utf8Decoder` that survives across calls:

```text
  input byte
      |
      +-- decoder idle, byte < 0x80 --> processAsciiByte()
      |
      +-- decoder idle, byte >= 0x80 -> utf8Feed()
      |        +-- usNeedMore --> return (nothing stored/echoed yet)
      |        +-- usScalar ----> processScalar(codepoint)
      |        +-- usInvalid ---> audit utf8Invalid, drop
      |
      +-- decoder pending -----------> utf8Feed()
               +-- usNeedMore ------> return
               +-- usScalar --------> processScalar(codepoint)
               +-- usInvalid -------> audit utf8Invalid; if reprocess,
                                      replay the same byte from ground state
```

This is the same decoder and width classifier from milestone 29
(`src/utf8.nim`). The line discipline uses `utf8CellWidth` to know whether a
completed scalar is narrow (1), wide (2), or combining/zero-width (0), and
`utf8Encode` (`src/utf8.nim:92`) turns the scalar back into its canonical
1–4 byte UTF-8 sequence for the edit buffer and echo. Valid UTF-8 has a unique
shortest encoding, so canonical re-encoding reproduces the exact bytes that
were typed.

The replay rule is what keeps control keys responsive. Suppose the user sends
`E2 82` (the start of a three-byte scalar) and then presses Enter (`0A`). The
decoder reports `usInvalid` with `reprocess = true`, `lineFeed`
(`src/line.nim:234`) increments `utf8Invalid`, and loops to process the same
`0A` byte in ground state. The result is an empty submitted line, not a wedged
prompt waiting forever for a continuation byte. The same happens when a
truncated sequence is followed by Ctrl-C: the partial bytes are dropped and
the Ctrl-C still raises `leSigInt` and echoes `^C\n`. When a fresh valid lead
byte interrupts a partial sequence, the lead starts a new scalar cleanly.
Malformed bytes are not inserted as replacement characters in the input line;
they are dropped and counted in `audit.utf8Invalid`. C1 controls
(`U+0080..U+009F`) are valid UTF-8 but are ignored as non-printable input.

## Editing scalars instead of bytes

If the edit buffer only held bytes, Backspace would need to guess how many
bytes belong to the last scalar and how many cells it occupied. `LineDiscipline`
instead keeps the byte buffer together with a parallel record for each scalar
(`EditScalar`, `src/line.nim:47`):

```text
  edit bytes:   [ h ][ i ][ E4 B8 AD ][ CC 81 ]
  editScalars:  {start=0,len=1,width=1}
                {start=1,len=1,width=1}
                {start=2,len=3,width=2}
                {start=5,len=2,width=0}
  editLen = 7 bytes, editCount = 4 scalars, editCells = 4 cells
```

`appendScalar` (`src/line.nim:122`) stores a scalar only if its complete byte
sequence plus the reserved newline fits in `LineEditSize = 256` and there is a
record slot free. If it does not fit, `audit.overflows` increments and nothing
is stored or echoed, so a 4-byte emoji can never leave half its bytes in the
line. For an accepted scalar it appends the bytes, records start/length/width,
adds the width to `editCells`, increments `audit.bytesIn` by the byte count,
and echoes the exact bytes through `LineFeedResult.echo` (which holds up to
four bytes, `LineEchoMax = 4`).

`popScalar` (`src/line.nim:151`) implements Backspace/DEL at the scalar level.
It pops one record, shrinks `editLen` by that record's byte length, subtracts
its width from `editCells`, increments `audit.erases` once, and sets
`res.eraseBackspaces` to the record's display width. That single number drives
the existing echo path in `src/tty.nim`: `queueEchoLocked` writes `\b \b`
that many times after the IRQ top half returns. The consequences fall out
naturally:

- `é` (2 bytes, width 1) deletes both bytes and erases one cell;
- `中` (3 bytes, width 2) deletes all three bytes and erases two cells with
  two `\b \b` groups;
- a combining acute `U+0301` (2 bytes, width 0) deletes both bytes but erases
  zero cells, leaving the base character's cell untouched;
- Ctrl-U clears the edit records and requests `editCells` erases, so a line
  containing ASCII plus wide characters erases the correct total number of
  display cells.

`linePeek` (`src/line.nim:276`) is unchanged in shape: it copies the cooked
byte stream through the newline, so userspace receives the exact UTF-8 bytes
that were typed, not re-encoded text from the shell. `processAsciiByte`
(`src/line.nim:169`) keeps the existing control-key behavior; Ctrl-C and
Ctrl-Z reset the edit records and pending decoder state along with the line,
and Ctrl-D still submits a partial line without a newline or yields a
zero-length EOF event on an empty line.

Switching the terminal out of canonical mode resets the decoder in
`lineSetFlags` (`src/line.nim:77`). A partial multibyte sequence typed just
before `TCSETATTR` to raw mode cannot later combine with the first byte typed
after returning to canonical mode.

## Seeing it work

`tools/boot/test-tty.sh` already drives the normal shell over COM1 and checks
an exact transcript. Its live section now adds four UTF-8 editing steps:

1. type `echo café` and run it: the kernel echoes the command bytes exactly and
   the shell's `echo` output is `café`;
2. type `echo A中`, press Backspace, then `B`: the line becomes `echo AB`;
   the echoed erase sequence is two `\b \b` groups for the two-cell wide
   scalar;
3. type `echo e` + combining acute, press Backspace, then `Z`: the line becomes
   `echo eZ`; the combining scalar was deleted without any visual erase bytes;
4. type `echo x中`, press Ctrl-U, then `echo ok`: Ctrl-U emits eight `\b \b`
   groups for the six ASCII columns plus two wide columns, and `echo ok`
   produces `ok`.

Observed output:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model variant's summary line now reports the new malformed-byte audit:

```text
TTY: summary lines=20 erases=3 interrupts=2 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7
```

The raw COM1 transcript for the new steps, shown with escape bytes spelled
out, is:

```text
katana:/> echo caf\xc3\xa9\n
caf\xc3\xa9\n
katana:/> echo A\xe4\xb8\xad\x08 \x08\x08 \x08B\n
AB\n
katana:/> echo e\xcc\x81Z\n
eZ\n
katana:/> echo x\xe4\xb8\xad
          (\x08 \x08 repeated 8 times)
          echo ok\n
ok\n
katana:/> 
```

The path `echo` output prints the same UTF-8 bytes the shell received back
through the console sink: the framebuffer decodes and renders `café` with
its narrow fallback/ASCII cells while the serial mirror carries the exact
original bytes once. The model variant (`testUtf8Editing`,
`src/linetest.nim:212`) additionally verifies:

- split 2-byte scalar completion: no echo on the lead byte, exact 2-byte echo
  on completion, cooked line bytes `A\xc3\xa9\n`;
- wide scalar echo and Backspace `eraseBackspaces == 2`, cooked line `X\n`;
- combining scalar echo, Backspace `eraseBackspaces == 0`, base preserved;
- Ctrl-U over ASCII + wide + combining: `eraseBackspaces == 4`;
- 4-byte emoji echo all four bytes at once and cooked line preservation;
- lone continuation, overlong `C0 AF`, truncated sequence followed by ASCII,
  Ctrl-C, newline, and fresh lead replay, with `utf8Invalid` reaching 7;
- capacity overflow rejecting a complete 4-byte scalar with no partial echo,
  then Ctrl-U clearing the 253-byte line with 253 erases;
- leaving canonical mode mid-sequence clearing the pending decoder so the next
  ASCII byte is processed normally.

The `src/consoletest.nim` UTF-8 model also checks `utf8Encode` round-trips
against `utf8Feed` for 1-, 2-, 3-, and 4-byte scalars plus surrogate and
out-of-range rejection.

## What was verified and what was not

Verified under QEMU/OVMF:

- `utf8Encode`: canonical bytes for ASCII, Latin-1, CJK, emoji, and
  `U+10FFFF`; zero return for surrogates and values above `U+10FFFF`;
  encode/decode round-trips through `Utf8Decoder`;
- canonical line model: exact UTF-8 echo/cooked bytes for split 2-byte and
  4-byte scalars, width-aware Backspace for wide and combining scalars,
  Ctrl-U total cell width, C1/overlong/lone-continuation/truncated handling,
  ASCII/control replay after a truncated sequence, newline/Ctrl-C recovery,
  no partial scalar on overflow, and decoder reset when leaving canonical
  mode;
- live shell over COM1: `echo café`, wide Backspace with two erase groups,
  combining Backspace with no erase bytes, Ctrl-U over mixed ASCII/wide input,
  exact full transcript including existing Ctrl-C/Ctrl-D/raw/signal cases, and
  clean shutdown;
- `just test-console`, `just test-tty`, `just test-utf8`, `just test-terminal`,
  and `just check`.

Not implemented or verified:

- no grapheme-cluster segmentation: a combining mark is a separate width-0
  edit scalar, so Backspace deletes the mark separately from its base;
- no cursor-left/right editing, mid-line insertion, word erase, or history;
  canonical editing remains end-of-line append/pop/Ctrl-U only;
- raw mode does not decode UTF-8 or validate bytes; it passes them through to
  readers unchanged;
- the shell fixture is still byte-oriented and applies no tokenization or
  display-width rules to UTF-8 input; `echo` simply writes the bytes back.

## Summary

1. `src/utf8.nim` gains `utf8Encode`, the canonical inverse of `utf8Feed` for
   valid scalars with explicit invalid-input returns.
2. `src/line.nim` decodes UTF-8 incrementally in canonical mode, stores each
   scalar with its byte length and cell width, echoes exact bytes, erases by
   width on Backspace/Ctrl-U, audits and drops malformed bytes while replaying
   following ASCII/controls, never splits a scalar on overflow, and clears
   partial decoder state when leaving canonical mode.
3. `src/linetest.nim`, `tools/boot/test-tty.sh`, and `src/consoletest.nim`
   verify the model and live shell transcript, including the new
   `utf8Invalid` audit counter.

## Things to try

- Feed `E2 82` then Ctrl-U from the shell. Which loop iteration handles the
  invalid partial sequence, and why does Ctrl-U still clear the existing line?
- Change `popScalar` to always report one erase cell for combining marks, then
  rerun `just test-tty`; which live transcript bytes change and what appears
  on screen under the base character?
- Set `LineEchoMax` to 2 and rerun `just test-console`/`just test-tty`. Which
  scalar fails to echo completely, and how would you make echo chunked instead
  of per-scalar?
- Type a 4-byte emoji into a 253-byte line and press Backspace. Why is the
  overflow rejection atomic, and what state would you need if bytes were
  appended before validation?
