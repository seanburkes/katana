# 29. UTF-8 and Wide Characters

Suppose a terminal program prints `中文` or `café`. The bytes that reach the
terminal are not characters: `中` is three bytes, `é` is two, and an emoji can
be four. If the grid treats every byte as one character, the text turns into
noise or disappears, and every cursor position after it drifts. Even after
decoding, not every character is one cell wide: a CJK ideograph or fullwidth
letter normally occupies two columns, while a combining accent such as
`U+0301` occupies none — it decorates the character before it. The terminal
needs a decoder that can pause in the middle of a multi-byte sequence, a
width rule for each scalar, and a cell model that understands a character can
span two cells.

That is the crux of this milestone. Milestone 28 finished the query/input-mode
surface, but the framebuffer console still stored one `char` per cell and
rendered only the 8x16 ASCII bitmap font. We add a bounded incremental UTF-8
decoder and cell-width classifier (`src/utf8.nim`), teach console cells about
narrow, wide-lead, and continuation widths (`src/console.nim`), define what
happens when the ASCII-only font encounters non-ASCII scalars, and prove the
whole path with model tests plus a live `/bin/utf8probe` probe.

## Bytes become scalars, one byte at a time

UTF-8 encodes a Unicode scalar value as one to four bytes. The lead byte says
how many continuation bytes follow and carries the top payload bits; every
continuation byte starts with `10` and carries six more bits:

```text
  0xxxxxxx                              -> 1 byte
  110xxxxx 10xxxxxx                     -> 2 bytes
  1110xxxx 10xxxxxx 10xxxxxx            -> 3 bytes
  11110xxx 10xxxxxx 10xxxxxx 10xxxxxx   -> 4 bytes
```

Katana receives terminal output one byte at a time from `SYS_WRITE`, and a
write may split a character across calls. `src/utf8.nim` therefore models a
small state machine rather than a whole-string decoder. `Utf8Decoder` holds
only the partial payload, the remaining continuation count, and the minimum
allowed scalar for the current sequence length (to reject overlong forms).
`utf8Feed` (`src/utf8.nim:42`) returns a `Utf8Step`:

- `usNeedMore` — the byte was a valid lead or continuation and the scalar is
  not complete yet;
- `usScalar` — a scalar completed in `codepoint`;
- `usInvalid` — the bytes do not form a legal scalar.

The decoder rejects overlong encodings (for example an `é` written with three
bytes instead of two), UTF-16 surrogates `U+D800..U+DFFF`, values above
`U+10FFFF`, `C0`/`C1`/`F5..FF` leads, and lone continuation bytes. The subtle
case is an incomplete sequence interrupted by something else. If the terminal
has received `E2 82` (the start of a 3-byte scalar) and then receives `A`, the
partial sequence is invalid, but the `A` is a perfectly good ASCII character.
`utf8Feed` resets the decoder, returns `usInvalid` with `reprocess = true`,
and the caller emits `U+FFFD` for the broken partial sequence and feeds the
`A` again in ground state. The same rule lets an ESC terminate a partial
sequence without swallowing the escape sequence that follows.

`utf8CellWidth` (`src/utf8.nim:92`) classifies the completed scalar. Width `0`
covers combining marks (for example `U+0300..U+036F`), variation selectors,
zero-width format controls, and Hangul medial/final Jamo. Width `2` covers the
East Asian wide/fullwidth ranges (CJK ideographs, Hangul syllables, Hiragana,
Katakana, fullwidth forms, CJK extensions) and common emoji blocks. Everything
else is width `1`. The table is bounded code ranges, not a full Unicode
database; the goal is correct terminal alignment for the scripts and symbols a
user is likely to print.

## Where the decoder meets the ANSI parser

The console already feeds bytes into the bounded `AnsiParser`. Escape
sequences are ASCII, so UTF-8 bytes should only be decoded when the parser is
in `astGround` — outside a CSI/OSC/DCS sequence. In `src/console.nim`,
`consoleWriteChar` (`src/console.nim:984`) runs a small loop:

```text
  byte arrives
      |
      +-- parser not ground, decoder idle ---> ansiFeed() as before
      |
      +-- decoder active or (ground and byte >= 0x80)
              |
              v
        utf8Feed(byteDecoder, byte)
              |
              +-- usNeedMore -----------> done, byte consumed
              +-- usScalar ------------> applyScalarPrint(codepoint)
              +-- usInvalid -----------> draw U+FFFD, then if reprocess
                                         loop to feed the same byte again
```

Bytes `>= 0x80` inside a CSI sequence go straight to the existing parser,
which already discards non-final bytes, so `ESC [ 31 <UTF-8> m` still means
SGR red rather than printing the UTF-8 payload. `ESC c` reset calls
`resetTerminalState` (`src/console.nim:453`), which calls `utf8Reset` along
with clearing parser, SGR, grid, and input modes. A partial sequence cannot
leak across a reset.

The raw COM1 mirror is unchanged. `consoleWriteTerminalChar`
(`src/console.nim:1026`) still sends every original byte to the serial port
once; the host serial terminal does its own UTF-8 decoding, and Katana's
framebuffer path decodes the same bytes independently. Serial fallback mode
never decodes at all.

## Cells, widths, and fallback glyphs

A `ConsoleCell` (`src/console.nim:56`) no longer stores `char`; it stores a
Unicode scalar `cp` and a `width` byte:

```text
  width = 1  narrow cell: ASCII glyph, narrow fallback, or blank
  width = 2  lead cell of a wide scalar
  width = 0  continuation cell of a wide scalar
```

The layout half is pure so it can be unit-tested without a framebuffer.
`consolePutScalarLayout` (`src/console.nim:155`) uses the same wrap/scroll
rules as the old byte layout, but advances by `utf8CellWidth`. A combining
scalar returns `coNone` and leaves cursor and grid alone. A wide scalar needs
two still-contiguous columns: if only one column remains at the end of a line,
the layout wraps to column 0 of the next line before placing it, scrolling if
that line is on the bottom margin. If the whole screen is only one column
wide, the wide scalar collapses to a one-column fallback rather than
overflowing the grid.

The actual write path, `writeScalarCell` (`src/console.nim:590`), places a
lead cell with `width = 2` and a continuation cell with `width = 0`, then
advances two columns. A wide character is therefore never split across a line
boundary.

The font is still the ASCII 8x16 bitmap from `src/font8x16.nim`, so there are
no real CJK or emoji glyphs to draw. Instead the milestone defines a
deterministic fallback:

- printable ASCII (`0x20..0x7E`) draws its normal 8x16 glyph;
- any other narrow scalar draws the font's `?` replacement glyph;
- a wide scalar draws a hollow 16x16 box spanning the two cells — foreground
  pixels on the outer border and background pixels inside (`drawWideBoxHalf`,
  `src/console.nim:355`). The lead cell draws the left 8 columns and the
  continuation draws the right 8 columns, so either half can be redrawn or
  inverted independently;
- combining scalars are dropped after consuming their bytes. They do not
  advance the cursor or overwrite the base cell.

Reverse-video and cursor inversion run through `cellEffectiveColors` before
the box is drawn, so `ESC [ 7 m` turns the box border into the background
color and the interior into the foreground color. `drawCell`
(`src/console.nim:378`) is the single renderer for all three cell kinds.

## Wide pairs under editing

Wide cells introduce a new kind of invariant: a `width = 2` lead must always
be immediately followed by a `width = 0` continuation, and a continuation
must always have a lead immediately before it. A cursor move can point at
either half, and erase/insert/delete operations can cut a pair at a rectangle
edge or the right margin.

Two small rules keep the grid consistent:

1. **Overwrites detach the old pair first.** `detachWideAt`
   (`src/console.nim:577`) blanks the partner of any wide cell being
   overwritten. Writing `X` over the continuation of `中` clears the lead
   cell; writing `Y` over the lead clears the continuation. The caller
   redraws the row so pixels and shadow agree.
2. **Edits normalize each touched row.** `normalizeRow`
   (`src/console.nim:298`) scans left to right: a wide lead with no adjacent
   continuation becomes a narrow fallback (`width = 1`, keeping its scalar so
   it renders `?`), and an orphan continuation with no preceding lead becomes
   a blank cell. Erase rectangles call this after clearing cells; ICH, DCH,
   and ECH call it before redrawing the row. Vertical scrolling copies whole
   cell rows, so wide pairs stay intact across a scroll.

This is enough for the existing full-screen operations to remain safe around
UTF-8 text: erasing or inserting into the middle of a wide character cannot
leave a half-drawn box that later confuses rendering or cursor movement.

## Seeing it work

`tools/fixtures/utf8probe.c` runs as `/bin/utf8probe`. It:

1. clears the screen, homes the cursor, and hides it;
2. writes a narrow row `A` + `é` (2 UTF-8 bytes) + `B`;
3. writes `e` + combining acute + `Z` to show the mark takes no cell;
4. writes CJK `中`, emoji `😀`, and fullwidth `Ａ`, each followed by an ASCII
   marker, to show two-column boxes and cursor advance;
5. writes a lone continuation byte `80` then `X`, and a truncated `E2 82`
   sequence interrupted by `ESC [ 8;1H F`, to show replacement recovery;
6. writes `UTF8: wide ok` on row 9 and exits 0.

`tools/boot/test-utf8.sh` drives `run /bin/utf8probe` over COM1, checks the
exact raw COM1 byte stream once between the echoed command and
`run: exit status 0`, and takes a QEMU monitor screendump. It checks exact
pixel patterns: ASCII glyphs are present, the narrow fallback cell for `é`
matches the `?` glyph and the replacement cells for malformed input, the
combining mark leaves `Z` directly after `e`, and each CJK/emoji/fullwidth
pair is an exact 16x16 white-bordered black box with the next ASCII marker at
column 2. Observed output:

```text
$ just test-utf8
  ok    live: /bin/utf8probe raw UTF-8 stream, fallback/wide/combining cells (build/serial-utf8.bin)
utf8: all variants passed
```

The raw COM1 transcript shows the original UTF-8 bytes mirrored exactly and
the replacement bytes absent from the host stream (the terminal decides how
to render `U+FFFD`; COM1 only mirrors the input bytes):

```text
katana:/> run /bin/utf8probe
<ESC>[2J<ESC>[H<ESC>[?25lA<C3 A9>B
e<CC 81>Z
<E4 B8 AD>B
<F0 9F 98 80>C
<EF BC A1>D
<80>X
<E2 82><ESC>[8;1HF
<ESC>[9;1HUTF8: wide ok
<ESC>[?25h
run: exit status 0
katana:/>
```

The console self-test covers the decoder and renderer directly:

```text
$ just test-console
  ok    model: 'CONSOLE: model ok' and KATANA: CONSOLE OK once (build/serial-console-0.bin)
  ok    framebuffer-console: 'CONSOLE: fb ok' and KATANA: CONSOLE OK once (build/serial-console-1.bin)
  ok    serial-fallback: 'CONSOLE: serial fallback ok!' and KATANA: CONSOLE OK once (build/serial-console-2.bin)
console: all variants passed
```

The model variant (`checkUtf8Model`, `src/consoletest.nim:379`) exercises
valid scalars, boundary values `U+0080`, `U+0800`, `U+10000`, `U+10FFFF`,
invalid leads, overlong/surrogate/out-of-range completions, truncated replay,
width classification, and scalar layout wrapping/scrolling. The framebuffer
variant (`checkUtf8Framebuffer`, `src/consoletest.nim:982`) checks the `?`
fallback and 16x16 wide-box pixels with `checkWideBoxCell`
(`src/consoletest.nim:960`), combining non-advance, reverse-video box colors,
wide overwrite/DCH/ECH cleanup, last-column wide wrap, malformed recovery,
ESC interrupting a partial sequence, `ESC c` reset, and UTF-8 inside CSI
being ignored.

The initramfs now packs 22 entries including `/bin/utf8probe`
(`mkinitramfs: build/initramfs.img 192501 bytes, 22 entries`); the filesystem
test's expected entry count moved from 21 to 22.

## What was verified and what was not

Verified under QEMU/OVMF:

- decoder model: ASCII, 2-, 3-, and 4-byte scalars, boundary scalars,
  overlong, surrogate, above-`U+10FFFF`, invalid lead/lone continuation,
  truncated sequence replay of ASCII and fresh leads, and `utf8Reset`;
- width model: combining/format/variation selectors/Hangul medial = 0,
  CJK/Hangul syllable/fullwidth/emoji = 2, Latin/Greek/Cyrillic/box drawing = 1;
- scalar layout model: narrow/wide/combining cursor advances, last-column wide
  wrap, bottom-row wide scroll, one-column collapse, combining no-op;
- framebuffer console: exact `?` fallback and 16x16 box pixels, reverse video,
  combining base preservation, wide overwrite/DCH/ECH cleanup, wide wrap
  scrolling, malformed recovery, ESC interrupt, `ESC c` reset, and UTF-8
  ignored inside CSI;
- live `/bin/utf8probe` through the shell: exact raw COM1 byte/escape stream
  once, screenshot pixel checks for every row, marker/status, clean exit, and
  shell prompt restoration;
- `just check` and the scoped `just test-console`, `just test-utf8`,
  `just test-fullscreen`, `just test-fs`, `just test-query`, and
  `just test-terminal` suites.

Not implemented or verified:

- no real Unicode glyph font: narrow non-ASCII is rendered as `?`, wide as a
  hollow box; combining marks are dropped rather than composed;
- no grapheme cluster segmentation, emoji ZWJ sequences, bidirectional text,
  or locale/ambiguous-width configuration;
- canonical tty line editing is still byte-oriented and ignores bytes outside
  its existing ASCII rules; raw terminal input passes UTF-8 bytes through
  unchanged without decoding;
- serial fallback does not decode UTF-8 in the kernel (the host terminal does).

## Summary

1. `src/utf8.nim` provides a bounded incremental UTF-8 decoder with explicit
   need-more/scalar/invalid results, malformed-sequence replay, and a scalar
   cell-width classifier.
2. `src/console.nim` decodes UTF-8 in parser ground state, rejects malformed
   input as `U+FFFD` while recovering control bytes, stores scalar + width
   cells, lays out narrow/wide/combining scalars, normalizes wide pairs under
   edits, and renders ASCII glyphs, `?` narrow fallback, and 16x16 hollow wide
   boxes.
3. `src/consoletest.nim`, `/bin/utf8probe`, `tools/boot/test-utf8.sh`, and
   `just test-utf8` verify decoding, layout, cleanup, exact pixels, and the
   live raw COM1 stream.

## Things to try

- Put a combining mark before any base character. Where does the milestone's
  "drop" rule leave the cursor, and what would you store in the cell to make
  combining marks visible?
- Print a wide scalar in a terminal whose grid is exactly `cols - 1` columns
  wide at the bottom-right. Trace `consolePutScalarLayout` to see why it wraps
  before drawing and where the scroll happens.
- Change `normalizeRow` so an orphan wide lead is blanked instead of turned
  into a narrow fallback, then rerun `just test-console` and `just test-utf8`.
  Which cells change in the DCH/ECH screenshot checks?
- Feed `C3 A9` one byte at a time via separate `SYS_WRITE` calls with an ANSI
  query in between. Which state holds the partial scalar, and when does the
  cursor move?
