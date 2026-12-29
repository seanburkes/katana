# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — incremental reverse history search in the line editor

### Learning goal

Understand how a canonical line editor searches bounded command history while
the user types instead of making them recall and re-type an earlier line. After
the previous slice Ctrl-R is unhandled and history can only be browsed
line-by-line with Up/Down; there is no way to query the ring, step through
older matches, or cancel without disturbing the draft. This slice adds
readline-style incremental reverse history search: Ctrl-R enters search mode,
printable input extends a bounded search query, matches redraw a status line
over the edit row, repeated Ctrl-R advances to older matches, Backspace edits
the query by scalar, Enter accepts and submits the found entry, and Ctrl-G
cancels back to the untouched draft.

### Ordered checkpoints

1. Extend `src/line.nim` search state and history matching:
   - add bounded search state to `LineDiscipline`: active flag, query byte
     buffer and length (`LineHistorySize` cap), matched history age, and the
     current status-row screen cell count; reset it on line reset/flush and
     when leaving canonical mode;
   - add a substring matcher over the fixed history ring using the current
     query bytes, with empty query matching the newest entry and searches
     starting at a given history age; add an exact scalar-width helper for the
     status display;
   - add audit counters `reverseSearches` for Ctrl-R entries/advances and
     `searchCancels` for Ctrl-G aborts.
2. Implement the search command path and rendering:
   - Ctrl-R (`0x12`) enters search mode when inactive, starting with an empty
     query and the newest history match, and advances to the next older match
     when active; a failed or exhausted search stays put;
   - printable ASCII and validated UTF-8 scalars append canonical bytes to the
     bounded query and re-search from the newest entry; capacity overflow
     counts in `overflows` and leaves the query unchanged;
   - Backspace/DEL removes the last query scalar (full UTF-8 scalar, never a
     partial byte sequence) and re-searches from newest;
   - render `(reverse-i-search) '<query>': <match>` for a match and
     `(failed reverse-i-search) '<query>': ` when none matches, using
     display-cell backspace redraws and blanking old tail cells so the status
     fits the existing single-row model;
   - Ctrl-G cancels and redraws the untouched edit line/cursor; Enter accepts
     the match into the edit buffer (leaving history browsing), or keeps the
     draft on a failed search, then submits normally; Ctrl-C/Ctrl-Z keep their
     discard-and-signal behavior; consume/ignore other controls and escape
     sequences in search mode without editing the hidden line.
3. Extend model and live tests:
   - `src/linetest.nim`: exact status redraw echoes for entering search,
     advancing with repeated Ctrl-R, query narrowing, failed search, and
     scalar-aware Backspace; UTF-8 query matching and backspace; Enter accept
     and submit; Ctrl-G cancel restoring a draft with its cursor; no-match
     Enter submitting the unchanged draft; Ctrl-C discard during search;
     leaving canonical mode clearing search state; query capacity overflow;
   - `tools/boot/test-tty.sh`: update the model summary regex for
     `reverseSearches` and `searchCancels`; add live COM1 transcripts that use
     Ctrl-R plus a typed query + Enter to execute an earlier history entry,
     and Ctrl-R + Ctrl-G to cancel back to a typed draft before submitting it.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/34-incremental-reverse-history-search.md` from observed
   output, including exact live COM1 transcripts, model summary, and what was
   not verified.

### Reproducible commands

```sh
just check
just test-tty
just test-utf8
just test-console
```

### Acceptance criterion

`just check` is green; `just test-tty` model checks prove bounded reverse
history search state, exact status redraws, UTF-8 query editing, accept,
cancel, failure, and overflow behavior, and its live COM1 transcripts show
Ctrl-R search accepted with Enter and canceled with Ctrl-G through the normal
shell with clean exit; `just test-utf8` and `just test-console` remain green.

### Verification checks

- Search entry: Ctrl-R from an edit line saves no copy by mutating the edit
  buffer; the status row shows the newest history match (or the failed prefix
  with empty history), increments `reverseSearches`, and a following Backspace
  or Ctrl-G leaves the original edit content and cursor intact.
- Query matching: typed ASCII/UTF-8 bytes narrow the query and re-search from
  newest; repeated Ctrl-R walks older matches and stops at the oldest match;
  no-match state renders the failed prefix; query Backspace removes one whole
  scalar and re-searches; query growth past `LineHistorySize` increments
  `overflows` without corrupting the display.
- Accept/cancel: Enter on a match loads that exact history entry into the edit
  buffer and submits it with newline/push/line audit; Enter on a failed search
  submits the original draft; Ctrl-G cancels, increments `searchCancels`,
  restores the edit line/cursor, and submits nothing; Ctrl-C raises SIGINT
  and discards search plus edit state; raw/canonical flag changes clear search
  state.
- Display: exact echo bytes for prompt/query/match status, backspace-based
  cell redraws, old-tail blanking, and restoration on cancel/accept, including
  wide/UTF-8 scalars.
- Live shell: exact COM1 byte transcripts for accepted and canceled searches,
  shell outputs, clean `exit`, and no failure diagnostics.
- Regression: `test-utf8` and `test-console` stay green.

### Out of scope

- No forward incremental search (`Ctrl-S`), regex or case-insensitive
  matching, history persistence across reboot, or editing within search mode
  beyond query Backspace.
- No tab completion, word-wise selection, configurable keymap, or multi-row
  wrap-aware redraw; the status remains one terminal row and history is still
  the bounded 8-entry ring.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
