# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — word erase, kill, and yank in the line editor

### Learning goal

Understand how an interactive line editor gives control keys editing semantics
beyond single-character edits: Ctrl-W erases the word before the cursor, Ctrl-U
kills from the start of the line to the cursor, Ctrl-K kills from the cursor to
the end, and Ctrl-Y yanks the most recently killed text back at the cursor.
Today Ctrl-U clears the whole line from any cursor position, Ctrl-W and Ctrl-K
are ignored, and there is no kill buffer to restore text after a mistaken kill.
This slice adds scalar word classification, a bounded kill buffer, all-or-
nothing yank insertion at the cursor, and readline-style Ctrl-A/E/B/F motion
aliases while preserving the compact end-of-line echo used by the current live
transcript.

### Ordered checkpoints

1. Extend `src/line.nim` scalar records and cursor editing:
   - store each `EditScalar`'s Unicode codepoint alongside start/length/width so
     word classification does not re-decode bytes;
   - add a fixed `killBuf: array[LineHistorySize, uint8]` plus `killBufLen` that
     survives line submission until `lineInit`, with each kill replacing the
     previous contents (single kill buffer, not a ring);
   - add Ctrl-A/E/B/F aliases for Home/End/Left/Right.
2. Add kill operations and yank:
   - Ctrl-W removes trailing whitespace before the cursor and then the
     non-whitespace scalar run before it, captures those bytes in the kill
     buffer, and uses compact `eraseBackspaces` when the cursor is at the end
     or bounded redraw when editing mid-line;
   - Ctrl-U now kills from the start of the line to the cursor (prefix), not
     the whole line: at the end it keeps the existing compact
     `eraseBackspaces` behavior and clears the line; mid-line it leaves the
     suffix in place, moves the cursor to zero, and redraws;
   - Ctrl-K kills from the cursor to the end of the line (suffix), captures the
     bytes, and redraws/blanks the removed tail; killing at an empty range is
     a no-op;
   - Ctrl-Y inserts the current kill buffer at the cursor, rebuilding UTF-8
     scalar/width records, rejecting the whole insertion on capacity overflow
     without partial text, leaving history browsing, and redrawing;
   - audit `wordErases`, `tailKills`, and `yanks` alongside the existing line
     counters, and keep Ctrl-C/Ctrl-Z/submission clearing browsing while the
     kill buffer persists.
3. Extend model and live tests:
   - `src/linetest.nim`: Ctrl-W at end and mid-line (including trailing spaces,
     multiple words, and wide scalars), Ctrl-U prefix kill vs end-of-line
     compact kill, Ctrl-K suffix kill, Ctrl-Y insertion at start/middle/end and
     overflow rejection, empty-kill yank no-op, kill-buffer persistence across
     lines, and Ctrl-A/E/B/F cursor motion;
   - `tools/boot/test-tty.sh`: extend the live COM1 shell transcript with a
     Ctrl-W word erase followed by replacement text and a Ctrl-U + Ctrl-Y kill
     and yank of a command, and update the model summary regex for the new
     audit counters.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/32-word-erase-kill-and-yank.md` from observed output,
   including the exact live COM1 transcript and model summary.

### Reproducible commands

```sh
just check
just test-tty
just test-console
just test-terminal
just test-utf8
```

### Acceptance criterion

`just check` is green; `just test-tty` model checks prove word erase, prefix/
suffix kills, kill-buffer yank with UTF-8 widths and overflow rejection, and
control-key cursor motion, and its live shell transcript shows Ctrl-W word
erasure and Ctrl-U/Ctrl-Y kill-and-yank through the normal shell over COM1 with
clean shutdown; `just test-console`, `just test-terminal`, and `just test-utf8`
remain green.

### Verification checks

- Word erase: Ctrl-W at end uses compact `eraseBackspaces` equal to the killed
  display cells; mid-line Ctrl-W redraws the shorter line and blanks the tail;
  repeated Ctrl-W removes word plus connecting whitespace in scalar order;
  wide scalars erase their full display width; cursor at zero is a no-op.
- Kill/yank: Ctrl-U removes only the prefix before the cursor, leaves the
  suffix and moves the cursor to zero, captures the prefix bytes, and at the
  end still emits `eraseBackspaces = oldCells`; Ctrl-K removes only the suffix
  at the cursor and is silent at end; Ctrl-Y inserts the killed UTF-8 text at
  the cursor with all-or-nothing capacity rejection and counts one yank; empty
  kill buffer yanks nothing; kill buffer survives submit but resets on
  `lineInit`.
- Motion/audit: Ctrl-A/E/B/F move/clamp like Home/End/Left/Right and increment
  `cursorMoves` only on real moves; `wordErases`, `tailKills`, and `yanks`
  match operations; existing overflows/utf8Invalid/history counters remain
  intact.
- Live shell: exact COM1 transcript for Ctrl-W word replacement and Ctrl-U/
  Ctrl-Y kill/yank, shell outputs, clean `exit`, no failure diagnostics.
- Regression: `test-console`, `test-terminal`, and `test-utf8` stay green.

### Out of scope

- No multi-entry kill ring, kill coalescing across consecutive kills, or yank
  rotation (`Alt-Y`); one bounded last-kill buffer is enough for this slice.
- No word-wise cursor motion/selection (`Ctrl-Left/Right`, `Alt-B/F`), no
  incremental search (`Ctrl-R`), no completion, and no persistent history or
  kill buffer across reboot.
- No grapheme-cluster segmentation: combining marks remain separate width-0
  scalars; word classification is whitespace-delimited scalar runs.
- No multi-row wrap-aware redraw; the editor still assumes the edit line fits
  on one terminal row, and raw mode stays byte-exact passthrough.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
