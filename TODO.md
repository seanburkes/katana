# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — UTF-8-aware canonical line discipline

### Learning goal

Understand how a canonical terminal line discipline edits characters rather
than bytes. The console can already render UTF-8 and wide scalars, but the
canonical input path still stores raw bytes, drops every byte outside ASCII,
and erases one byte per Backspace cell. If a user types `é`, `中`, or a
combining mark at the shell prompt, the line must echo the original UTF-8
bytes, Backspace must remove one complete scalar and erase its display width,
Ctrl-U must erase the total cell width, and a malformed byte stream must not
split or wedge the edit buffer. This slice adds an incremental UTF-8 decoder
and width-aware edit records to the canonical line discipline while leaving
raw mode byte-exact.

### Ordered checkpoints

1. Add bounded scalar encoding back to `src/utf8.nim`:
   - `utf8Encode(cp, dst)` returns the canonical 1–4 byte UTF-8 sequence length
     for a valid scalar (0 for surrogates/out-of-range), matching the decoder's
     accepted set;
   - add encode/decode round-trip model checks in `src/consoletest.nim`.
2. Make `src/line.nim` character- and width-aware:
   - `LineDiscipline` carries a bounded `Utf8Decoder`; canonical input
     accumulates one to four bytes until a scalar completes, rejects/audits
     malformed sequences, and replays a non-continuation ASCII/control byte so
     Enter/Backspace/Ctrl-C/Ctrl-D still work after a truncated sequence;
   - edit storage keeps per-scalar byte start/length/width records alongside
     the byte buffer, appends canonical encoded bytes only when the full scalar
     fits (never a partial scalar), and delivers the exact UTF-8 bytes plus
     newline to `linePeek`;
   - printable non-ASCII scalars (including width-0 combining marks) echo their
     exact bytes with `LineFeedResult.echo` (up to 4 bytes); Backspace removes
     one scalar and reports `eraseBackspaces = scalar width` (0 for combining);
     Ctrl-U reports the sum of scalar cell widths; C1 controls are ignored;
   - audit `utf8Invalid` counts rejected/malformed byte sequences; leaving
     canonical mode resets any pending partial decoder state.
3. Extend model and live tests:
   - `src/linetest.nim`: multi-byte echo and cooked bytes, wide/combining
     Backspace cell counts, Ctrl-U wide cell total, 4-byte emoji echo, invalid
     lead/continuation/overlong/truncated-replay recovery, truncated ESC/Ctrl-C
     handling, capacity overflow with no partial scalar, raw-mode byte
     pass-through unchanged;
   - `tools/boot/test-tty.sh`: extend the live COM1 shell transcript with typed
     UTF-8 `echo` output, Backspace deleting a wide scalar with two `\b \b`
     groups, combining mark deletion without a visual erase, and Ctrl-U over
     mixed ASCII/wide input; update the model summary regex if `utf8Invalid` is
     reported.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/30-utf8-aware-line-discipline.md` from observed output,
   including the exact live COM1 transcript.

### Reproducible commands

```sh
just check
just test-console
just test-tty
just test-utf8
just test-terminal
```

### Acceptance criterion

`just check` is green; `just test-console` still passes decoder/layout/pixel
checks including encode round-trips; `just test-tty` model checks prove
UTF-8 scalar editing, width-aware erasing, malformed recovery, and capacity
behavior, and its live shell transcript shows exact UTF-8 input echo, wide
Backspace erase bytes, combining deletion without erase, Ctrl-U cell-count
erase, UTF-8 `echo` output, and clean shutdown; `just test-utf8` and
`just test-terminal` remain green.

### Verification checks

- Decode/encode model: `utf8Encode` lengths/bytes for 1–4 byte scalars and
  rejection of surrogate/out-of-range values; round-trips with `utf8Feed`.
- Line model: canonical echo of exact UTF-8 bytes (including 4-byte scalars),
  cooked line bytes preserve original UTF-8, Backspace reports 1/2/0 erase
  cells for narrow/wide/combining scalars, Ctrl-U reports total cells,
  malformed sequences are ignored and audited while following ASCII/control
  bytes replay normally, truncated sequence before newline/Ctrl-C does not
  wedge the line, overflow never stores half a scalar, and raw mode leaves
  bytes untouched.
- Live shell: exact COM1 transcript for UTF-8 echo, wide Backspace (`\b \b`
  twice), combining deletion (no erase bytes), Ctrl-U width erase, clean
  `exit`, no failure diagnostics.
- Regression: existing `test-console`, `test-utf8`, `test-terminal`, and
  scoped `test-tty` suites stay green.

### Out of scope

- No grapheme-cluster segmentation or combining-mark composition: a combining
  mark is one width-0 edit scalar and Backspace deletes that scalar separately
  from its base.
- No cursor-left/right arrow editing, word erase, history, or arbitrary
  mid-line insertion; canonical editing remains end-of-line editing.
- Raw mode stays byte-for-byte passthrough with no UTF-8 decoding, validation,
  or width tracking; no locale/ambiguous-width configuration.
- The shell stays byte-oriented: it receives and prints the line bytes
  verbatim without its own tokenization or display-width rules.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
