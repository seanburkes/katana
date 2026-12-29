# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — bracketed paste handling in the line editor

### Learning goal

Understand how a terminal distinguishes pasted text from typed keystrokes so a
canonical line editor can insert a paste literally instead of executing each
embedded control byte as an editing command or signal. After milestone 35 the
console and tty already model bracketed-paste mode and an encoder can wrap paste
bytes in `CSI 200~ ... CSI 201~`, but the line discipline treats those markers
as unknown escapes and interprets every byte between them as normal input: a
pasted newline submits and a pasted Ctrl-C raises SIGINT. This slice adds a
bracketed-paste capture mode to `LineDiscipline`: the start marker enters paste
capture, pasted printable ASCII and UTF-8 scalars accumulate in a bounded buffer
with CR/LF/TAB normalized to spaces and other controls dropped, the end marker
commits the line at the cursor with one redraw, and oversized pastes reject
all-or-nothing with an overflow count.

### Ordered checkpoints

1. Extend line-discipline state and escape recognition in `src/line.nim`:
   - add bounded paste capture state (`active`, buffer and length, overflow
     flag, end-marker prefix match position) and reset it when leaving
     canonical mode;
   - recognize the exact `CSI 200~` start marker in the canonical escape
     parser only when not searching; while capturing, recognize the exact
     `CSI 201~` end marker with prefix mismatch flush so literal marker-like
     bytes recover instead of wedging paste mode;
   - add audit counters `pastes` for completed paste operations, `pasteBytes`
     for bytes inserted by pastes, and `pasteDrops` for control/invalid bytes
     discarded during capture.
2. Implement literal paste capture and commit:
   - while active, bypass normal key/escape/search dispatch: printable ASCII
     and validated non-C1 UTF-8 scalars buffer as literal content; CR/LF/TAB
     become a space; other C0/DEL bytes and invalid UTF-8 are dropped and
     counted; backspace, Ctrl-C/Ctrl-Z, Enter, and escape sequences have no
     editing or signal effect inside the markers;
   - buffer at most `LineEditSize` sanitized bytes and reject the whole paste
     with `overflows` incremented when the buffer or destination capacity is
     exceeded;
   - on the end marker commit the buffered text at the current cursor using
     the existing UTF-8 insertion/redraw path, leave history browsing, record
     audit counters, and emit no echo while the paste is incomplete;
   - empty pastes are accepted as no-ops, and leaving canonical mode discards
     an incomplete paste along with its buffer.
3. Extend model and live tests:
   - `src/linetest.nim`: exact echo/redraw for paste insertion at end and
     mid-line, newline/tab-to-space normalization, dropped Ctrl-C/Ctrl-Z/Enter/
     DEL/escape controls without signals or search, UTF-8 scalar paste and
     wide-character editing afterward, empty paste, marker-prefix mismatch
     recovery, over-capacity atomic rejection with overflow audit, and
     raw/canonical round-trip clearing capture state; add new counters to the
     summary and audit requirements;
   - `tools/boot/test-tty.sh`: update the model summary regex for the paste
     counters and add a live COM1 transcript where bracketed paste containing a
     newline, Ctrl-C, and UTF-8 bytes is inserted as one literal command line
     and submitted with a separate Enter after the end marker.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/36-bracketed-paste-line-editor.md` from observed output,
   including exact live COM1 transcript and model summary.

### Reproducible commands

```sh
just check
just test-tty
just test-query
just test-console
```

### Acceptance criterion

`just check` is green; `just test-tty` model checks prove bracketed-paste
capture, literal sanitization, UTF-8 insertion, marker mismatch recovery,
atomic overflow rejection, and canonical-mode reset, and its live COM1
transcript shows a pasted newline/Ctrl-C/UTF-8 line inserted literally and
submitted only by the later Enter with clean exit; `just test-query` and
`just test-console` remain green.

### Verification checks

- Start marker: `CSI 200~` enters capture with no echo and no edit/cooked
  bytes; bytes inside are not dispatched as Enter, Backspace, Ctrl-C/Ctrl-Z,
  Ctrl-R/Ctrl-S, history, or escape commands.
- Sanitization: printable ASCII and non-C1 UTF-8 scalars are retained; CR, LF,
  and TAB each become one space; other C0/DEL controls and invalid UTF-8 are
  dropped and increment `pasteDrops`; mid-line insertion redraws using the
  existing scalar/width records.
- End marker: `CSI 201~` commits the buffer at the cursor with one redraw,
  increments `pastes` and `pasteBytes`, emits no marker bytes, and an
  immediate following Enter submits the inserted line; empty paste is a no-op.
- Bounds and reset: > `LineEditSize` sanitized bytes reject the paste
  all-or-nothing and increment `overflows`; a mismatched end-marker prefix is
  flushed as literal bytes; leaving canonical mode clears active/pending paste
  state so a later typed key works normally.
- Display and live shell: exact model and COM1 echo bytes for pasted
  newline/Ctrl-C/UTF-8 line insertion and separate Enter submission; no failure
  diagnostics and clean exit.
- Regression: `just check`, `just test-query`, and `just test-console` stay
  green.

### Out of scope

- No shell-side `?2004h/l` enable/disable emission yet, no mouse input,
  clipboard source, multi-line edit buffer, or wrapping/bracketed-paste status
  indicator; the parser accepts markers regardless of console mode state.
- No paste during incremental search (search-mode escape sequences stay
  ignored), no paste undo, no line-editor status row, and no multi-row
  wrap-aware redraw.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
