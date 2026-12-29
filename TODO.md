# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — canonical cursor editing and command history

### Learning goal

Understand how an interactive line discipline turns arrow/Home/End/Delete key
sequences into edits at a cursor inside the line, and how recalled command
history reuses the same UTF-8 scalar records. Today canonical mode can only
append and pop at the end: arrow keys are ignored as C0 bytes, so their `[A`
payload gets inserted as text, and every edit rewrites only the tail. This
slice adds a bounded CSI input parser, a scalar-index cursor with mid-line
insertion and deletion, deterministic full-line redraw echo that respects wide
scalars, and a fixed-capacity command-history ring with draft preservation.

### Ordered checkpoints

1. Add cursor state and mid-line editing in `src/line.nim`:
   - `LineDiscipline` tracks `editCursor` as a scalar index (`0..editCount`);
     inserting a scalar shifts later bytes/records and adjusts their byte
     starts, while capacity checks still reject a complete scalar instead of
     splitting it;
   - Backspace removes the scalar before the cursor, Delete removes the scalar
     at the cursor, Home/End move to the start/end, and Left/Right move one
     scalar using its width; Ctrl-U clears the entire line from any cursor
     position and returns the cursor to zero;
   - at end-of-line, printable insertion and Backspace keep the existing
     compact echo (`echo` bytes / `eraseBackspaces = width`) so the current live
     transcript stays unchanged; cursor movement, mid-line edits, history
     recall, and Ctrl-U off the end use a bounded redraw that moves left with
     `\b`, reprints the new UTF-8 line, blanks any removed tail cells, and
     returns to the new cursor column (`LineEchoMax` sized for the worst
     255-byte line; `src/tty.nim` echo ring enlarged to match).
2. Parse terminal edit keys in canonical input:
   - a bounded escape state machine consumes `ESC [ A/B/C/D/H/F` for
     Up/Down/Right/Left/Home/End and `ESC [ 1/3/4/7/8 ~` for Home/Delete/
     End/Home/End;
   - unsupported or malformed CSI sequences are consumed without inserting
     their bytes and counted in `escapesIgnored`; a lone ESC followed by a
     normal key replays that key, and control bytes such as Enter/Ctrl-C are
     never swallowed by a partial CSI;
   - leaving canonical mode clears pending escape parser state like the UTF-8
     decoder; raw mode stays byte-exact.
3. Add bounded history in `src/line.nim`:
   - a fixed ring of `LineHistoryEntries = 8` lines (`LineHistorySize =
     LineEditSize` bytes each) records each non-empty submitted line in UTF-8
     bytes; Up recalls older entries newest-first and Down walks newer,
     restoring the saved draft and cursor when leaving history; boundary Up/Down
     is a no-op; editing while browsing leaves history mode; recall rebuilds
     scalar/width records so UTF-8 cursor editing still works on recalled lines;
   - reset history state on `lineInit`, clear browsing on submit/Ctrl-C/Ctrl-Z,
     and audit `cursorMoves`, `historyRecalls`, and `escapesIgnored` alongside
     the existing line counters.
4. Extend model and live tests:
   - `src/linetest.nim`: Left/Right/Home/End cursor movement, mid-line
     insert/backspace/Delete redraw echo and cooked bytes, cursor movement and
     deletion across wide scalars, Ctrl-U mid-line, unsupported/truncated CSI
     recovery (including Enter/Ctrl-C after a partial sequence), raw-mode parser
     reset, history recall/draft/edit/wrap behavior, and recalled UTF-8 editing;
   - `tools/boot/test-tty.sh`: extend the live COM1 shell transcript with
     Left/insert/End editing, Home/Delete or mid-line Backspace, Up/Down history
     recall and draft restore, and update the model summary regex for the new
     audit counters.
5. Update `docs/phase0-contract.md` and write
   `docs/tutorial/31-canonical-cursor-editing-and-history.md` from observed
   output, including the exact live COM1 transcript and model summary.

### Reproducible commands

```sh
just check
just test-tty
just test-console
just test-terminal
just test-utf8
```

### Acceptance criterion

`just check` is green; `just test-tty` model checks prove cursor movement and
mid-line edit semantics (including UTF-8 width and redraw bytes), CSI escape
recovery, bounded history recall/draft browsing, and raw-mode isolation, and
its live shell transcript shows cursor editing and history recall
through the normal shell over COM1 with clean shutdown; `just test-console`,
`just test-terminal`, and `just test-utf8` remain green.

### Verification checks

- Cursor model: Left/Right/Home/End update `editCursor` and emit the exact
  bounded redraw bytes for narrow/wide/combining text; insertion, Backspace,
  and Delete at arbitrary scalar positions change cooked bytes and cell widths
  correctly; end-of-line insertion/Backspace keep compact echo; Ctrl-U at the
  end keeps `eraseBackspaces` while mid-line Ctrl-U erases/redraws to empty;
  overflow still rejects a whole scalar.
- Escape model: supported CSI keys move/edit; unknown CSI sequences emit no
  text and increment `escapesIgnored`; lone ESC followed by a printable replays
  it; truncated CSI before newline or Ctrl-C does not wedge; switching to raw
  mode clears partial escape state.
- History model: submitted non-empty lines enter the ring; Up/Down walk
  newest-first and restore the saved draft/cursor; boundary Up/Down is silent;
  editing a recalled line leaves browsing; the ring keeps the newest 8 entries;
  recalled UTF-8 lines accept width-aware cursor edits.
- Live shell: exact COM1 transcript for cursor-editing and history commands,
  shell outputs, and clean `exit`, with no failure diagnostics.
- Regression: `test-console`, `test-terminal`, and `test-utf8` stay green.

### Out of scope

- No multi-row wrap-aware redraw: the line editor assumes the edit line fits
  the terminal row it started on, matching the existing shell prompt model.
- No word erase (`Ctrl-W`), kill-to-end (`Ctrl-K`), kill-to-cursor variants,
  search (`Ctrl-R`), tab completion, or persistent history across reboot.
- No grapheme-cluster segmentation: a combining mark remains a separate width-0
  scalar for cursor movement and history rebuilds.
- Raw mode stays byte-for-byte passthrough; the shell remains byte-oriented and
  does not tokenize Escape input itself.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
