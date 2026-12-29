# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — UTF-8 and wide characters

### Learning goal

Understand how a terminal turns a byte stream into characters and cells.
Terminal output is UTF-8: one glyph can be several bytes, some scalars occupy
two columns (CJK ideographs, fullwidth forms, emoji), and combining marks
occupy no column of their own. A byte-oriented cell grid that treats every
byte as one cell either drops non-ASCII text or misaligns every line after it.
This slice adds bounded incremental UTF-8 decoding, scalar width
classification, wide-cell/continuation-cell layout and editing, and a defined
fallback rendering rule for a font that only has printable ASCII glyphs.

### Ordered checkpoints

1. Add a pure bounded UTF-8 decoder and width classifier in `src/utf8.nim`:
   - incremental decoder over 1–4 byte scalars with explicit `need more`,
     `scalar`, and `invalid` outcomes; reject overlong encodings, UTF-16
     surrogates, values above `U+10FFFF`, lone continuation bytes, and
     invalid lead bytes; a malformed/truncated sequence emits `U+FFFD` and a
     non-continuation byte is replayed so ASCII/ESC/control handling recovers;
   - scalar cell width: `0` for combining/variation-selector/format scalars,
     `2` for East Asian wide/fullwidth and emoji ranges, `1` otherwise;
   - `utf8Reset` clears partial state and reset (`ESC c`) returns the console
     decoder to ground.
2. Extend the console cell model (`src/console.nim`):
   - cells store a Unicode scalar plus width kind (narrow, wide lead,
     continuation) instead of a single `char`;
   - a scalar layout model advances 1 column for narrow scalars, 2 for wide
     scalars, and 0 for combining scalars; wide output at the last column
     wraps before drawing (scrolling at the bottom margin) and a 1-column
     grid collapses wide scalars to narrow;
   - console byte input decodes UTF-8 in parser ground state only; partial
     sequences interrupted by ASCII/control bytes become `U+FFFD` and the
     byte is processed normally; UTF-8 bytes inside ANSI sequences stay
     ignored by the ASCII-only CSI parser;
   - overwrites, erase, ICH/DCH/ECH, line operations, and scrolling never
     leave orphan wide halves: overwrite clears the paired half, rectangular
     erase clears split pairs, and shifted clipped leads fall back to narrow
     while orphan continuations become blanks.
3. Define font/rendering rules for the ASCII-only 8x16 bitmap font:
   - printable ASCII (`0x20..0x7E`) draws its existing glyph;
   - other narrow scalars draw the font's `?` replacement glyph;
   - wide scalars draw a deterministic hollow 16×16 box spanning the lead and
     continuation cells (foreground border, background interior, inverted for
     cursor);
   - combining zero-width scalars are dropped without advancing or changing
     the base cell; cursor/attribute/reverse rendering works on wide cells.
4. Extend tests and add the live probe:
   - `src/consoletest.nim`: decoder model (valid 1–4 byte, boundary and
     malformed sequences, replay recovery), width classification, scalar
     layout (narrow/wide/combining/wrap/scroll), decoder reset and interruption
     by ESC, framebuffer fallback `?`/box pixels, wide overwrite/erase/edit
     cleanup, and combining base preservation;
   - add `/bin/utf8probe` (`tools/fixtures/utf8probe.c`) that prints ASCII,
     narrow non-ASCII, combining base+mark, CJK/Hangul/fullwidth/emoji wide
     cells, and malformed bytes with recovery through the shell, then a marker;
     raise the initramfs to 22 entries;
   - add `tools/boot/test-utf8.sh` / `just test-utf8`: drive `/bin/utf8probe`
     through the normal shell over COM1, assert the exact raw COM1 byte stream
     (including verbatim UTF-8 bytes) once, markers/status, clean shutdown, and
     QEMU monitor screendump cells for ASCII glyphs, `?` fallback, wide box
     pairs, combining cursor advance, and malformed recovery. Update
     `docs/phase0-contract.md` and write
     `docs/tutorial/29-utf8-and-wide-characters.md` from observed output.

### Reproducible commands

```sh
just check
just test-console
just test-utf8
just test-fullscreen
just test-all
```

### Acceptance criterion

`just check` is green; `just test-console` passes decoder/width/layout model
and exact framebuffer fallback/wide/combine/cleanup pixel checks; `just test-utf8`
runs `/bin/utf8probe` through the normal shell, observes the exact raw COM1
UTF-8 stream once, verifies the framebuffer screenshot shows correct narrow
fallback, wide pair, combining non-advance, and malformed recovery cells; and
`just test-all` passes with existing suites unchanged except the documented
22-entry initramfs count.

### Verification checks

- Decoder model: ASCII, 2/3/4-byte scalars, every boundary (valid and invalid),
  malformed lead/continuation, overlong, surrogate, out-of-range, truncated,
  and replay of a follow-up ASCII or lead byte after an error.
- Width model: combining/ZWJ/variation selectors = 0; CJK/Hangul/fullwidth/
  emoji = 2; Latin/Greek/Cyrillic/box drawing = 1.
- Layout/console: wide at last column wraps first, wide at last row scrolls,
  combining leaves cursor/grid unchanged, UTF-8 inside CSI is ignored, `ESC c`
  resets partial decoder state, wide overwrite/erase/edit/scroll has no orphan
  halves.
- Rendering: ASCII pixel-exact glyph unchanged; non-ASCII narrow equals the
  `?` glyph; wide lead+continuation equal the deterministic 16×16 box;
  cursor/reverse still render correctly.
- Live `/bin/utf8probe`: exact raw COM1 byte stream once, expected screenshot
  cells, clean exit status, no failure diagnostics, shell prompt restored.
- Regression: existing `test-console`, `test-fullscreen`, `test-query`,
  `test-terminal`, `test-tty`, `test-jobs`, and full `test-all` stay green.

### Out of scope

- No Unicode outline/bitmap font beyond 8x16 ASCII: non-ASCII glyphs use the
  documented `?` and wide-box fallbacks rather than real glyph shapes; no font
  fallback lookup table or glyph caching.
- No grapheme cluster segmentation, combining-mark composition/stacking,
  emoji ZWJ sequences, variation-selector rendering, or bidirectional text;
  combining marks are zero-width and dropped.
- Canonical tty line editing remains byte-oriented with its existing ASCII
  rules and does not decode UTF-8 for cursor/erase bookkeeping; raw input
  continues to pass bytes through unchanged.
- No serial-fallback UTF-8 processing (the host serial terminal handles it);
  no East Asian ambiguous-width configuration or locale-dependent width.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
