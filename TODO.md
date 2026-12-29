# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — word-wise motion and the kill ring in the line editor

### Learning goal

Understand how a canonical line editor moves and kills by words and how a small
bounded kill ring turns repeated kills into a single recoverable phrase. After
the previous slice Ctrl-W/Ctrl-U/Ctrl-K overwrite one kill buffer and Ctrl-Y
always yanks the newest kill; there is no way to move over a word, delete the
next word, keep earlier kills, or cycle past the most recent one. This slice
adds whitespace-delimited word motion (Alt-B/F and Ctrl-Left/Right), forward
word kill (Alt-D), an 8-entry bounded kill ring with same-direction kill
coalescing, and Alt-Y yank-pop rotation over the entries inserted by a yank.

### Ordered checkpoints

1. Extend `src/line.nim` state and escape parsing:
   - replace the single `killBuf` with a fixed 8-entry bounded kill ring
     (`LineKillRingEntries = 8`, `LineHistorySize`-byte entries), newest pointer,
     entry lengths, and count that survive submission until `lineInit`;
   - track kill-chain direction (`none`/`backward`/`forward`) and active yank
     range (`yankStart`/`yankEnd`, ring age, active flag); clear the chain on
     any non-kill editing/motion/history/submission/control command;
   - extend the escape parser with a second CSI numeric parameter and track
     whether it is parsing parameter two, preserving overflow/unknown-sequence
     rejection; recognize Alt-B/F/D/Y (`ESC b/f/d/y`) and
     `CSI 1;5C`/`CSI 1;5D` as word-wise commands.
2. Implement word motion, forward word kill, and the kill ring:
   - Alt-B/F and Ctrl-Left/Right move across whitespace-delimited scalar runs
     with the existing bounded redraw and cursorMoves accounting, plus a new
     `wordMoves` audit counter for real word moves;
   - Alt-D kills from the cursor to the end of the next whitespace-delimited
     word, uses bounded redraw, records `wordKills`, and preserves compact
     Ctrl-W/Ctrl-U end-of-line echo;
   - every kill pushes a new ring entry, or coalesces into the newest entry
     when the previous command was a kill in the same direction (backward
     prepends, forward appends, bounded by the entry capacity) and counts
     `killCoalesces`;
   - Ctrl-Y yanks the newest entry, records the inserted scalar range and marks
     the yank active; Alt-Y rotates through older ring entries by replacing the
     previous yank in place, rejecting an oversized replacement all-or-nothing
     with no partial text and counting `yankPops`.
3. Extend model and live tests:
   - `src/linetest.nim`: Alt-B/F and Ctrl-Left/Right motion with ASCII, wide
     scalars, boundaries, and exact redraw echoes; Alt-D word kill with wide
     text and boundary no-op; kill-ring ordering/wraparound, backward-prepend
     and forward-append coalescing, break-on-motion/typing rules; Ctrl-Y/Alt-Y
     rotation/wrap, one-entry/empty/no-prior-yank no-ops, and all-or-nothing
     yank-pop overflow rejection; update the previously lone-ESC test to use an
     unbound Alt key;
   - `tools/boot/test-tty.sh`: update the model summary regex for `wordMoves`,
     `wordKills`, `killCoalesces`, and `yankPops`; extend the live COM1 shell
     transcript with a Ctrl-Left/Alt-D word edit and a Ctrl-Y/Alt-Y kill-ring
     replacement, with exact expected bytes and clean shutdown.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/33-word-motion-and-kill-ring.md` from observed output,
   including exact live COM1 transcript, model summary, and what was not
   verified.

### Reproducible commands

```sh
just check
just test-tty
just test-utf8
just test-console
```

### Acceptance criterion

`just check` is green; `just test-tty` model checks prove word motion, forward
word kill, kill-ring coalescing and rotation, and all-or-nothing yank-pop
overflow behavior, and its live COM1 transcript shows Ctrl-Left/Alt-D word
editing and Ctrl-Y/Alt-Y kill-ring replacement through the normal shell with
clean exit; `just test-utf8` and `just test-console` remain green.

### Verification checks

- Word motion: Alt-B/F and Ctrl-Left/Right move by whitespace-delimited scalar
  runs using display-cell redraw, clamp at line boundaries with no echo/audit,
  handle wide scalars and combining marks, and increment `cursorMoves` and
  `wordMoves` only on real movement.
- Word kill: Alt-D removes the next word (including leading whitespace after
  the cursor) with redraw, increments `wordKills`, is a no-op at end, and
  coalesces consecutive forward kills by appending bytes; consecutive backward
  kills prepend bytes.
- Kill ring: newest entry is yanked by Ctrl-Y; earlier entries survive typing
  and other commands until `lineInit`; ring holds at most 8 entries and drops
  the oldest; motion/typing/yank breaks kill coalescing; Alt-Y rotates
  newest-to-oldest and wraps, replaces only the just-yanked range, updates the
  cursor, and refuses an oversized entry without changing the line while
  counting an overflow.
- Escape handling: `ESC b/f/d/y` and `CSI 1;5C`/`1;5D` are recognized without
  inserting payload; unknown Alt keys still replay printable bytes and count
  escapesIgnored; malformed/overflowed CSI sequences remain ignored.
- Live shell: exact COM1 byte transcript for the word edit and kill-yank-pop
  commands, shell outputs, clean `exit`, no failure diagnostics.
- Regression: `test-utf8` and `test-console` stay green.

### Out of scope

- No word-wise selection or shifted motions, no incremental search (`Ctrl-R`),
  no completion, and no persistent history or kill ring across reboot.
- No grapheme-cluster segmentation, custom keymap configuration, or kill-ring
  file persistence; word classification stays whitespace-delimited scalar runs.
- No multi-row wrap-aware redraw; the editor still assumes the edit line fits
  on one terminal row, and raw mode stays byte-exact passthrough.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
