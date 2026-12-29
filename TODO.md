# Katana TODO

Working queue. Direction lives in [ROADMAP.md](ROADMAP.md); completed milestones and
their evidence live in `docs/tutorial/`. Keep this list short: add work when it is
actionable, delete it when it is done or dropped.

## Next milestone — forward incremental history search in the line editor

### Learning goal

Understand how a directional search view can share bounded history-ring
matching and status rendering while moving toward either end of the history.
After milestone 34, `Ctrl-R` walks toward older entries and `Ctrl-S` is still
unhandled, so a user who has stepped back to an old match can only cancel or
walk further backward; there is no way to search toward newer entries or
reverse direction in place. This slice adds readline-style forward incremental
search: `Ctrl-S` enters forward search from the oldest history match, typed
input narrows the query and re-searches toward newer entries, repeated
`Ctrl-S` advances toward the newest match, `Ctrl-R`/`Ctrl-S` switch search
direction from an active match, and `Enter`/`Ctrl-G` accept or cancel exactly
as in reverse search.

### Ordered checkpoints

1. Generalize search state and matching in `src/line.nim`:
   - add a bounded `searchForward` direction flag beside the existing search
     state; clear it in `resetSearch()` and on accept/cancel so direction
     never leaks across prompts or raw/canonical switches;
   - add a forward matcher over the fixed history ring that scans ages from
     an upper bound toward newer entries (`historyCount` down to `1`) and
     shares the existing substring predicate; keep reverse matching intact;
   - add audit counter `forwardSearches` for forward search entries,
     direction switches, and advances that move the match.
2. Implement forward search commands and rendering:
   - `Ctrl-S` (`0x13`) enters forward search when inactive with an empty query
     and the oldest history match, and advances toward newer matches when
     already forward; an exhausted or failed advance stays put;
   - `Ctrl-R` while forward and `Ctrl-S` while reverse switch direction,
     searching from the current match toward the newly requested end without
     editing the hidden draft; a direction switch redraws the direction
     prefix even when the match stays the same;
   - query edits (printable scalar/ASCII and scalar Backspace) re-search from
     the appropriate boundary for the active direction: newest for reverse,
     oldest for forward;
   - render `(i-search) '<query>': <match>` and
     `(failed i-search) '<query>': ` with display-cell backspaces and old-tail
     blanking so the shorter forward status fits the existing single-row
     model;
   - keep `Enter` accept-and-submit, failed-search draft submit, `Ctrl-G`
     cancel, `Ctrl-C`/`Ctrl-Z` discard-and-signal, and ignored escape sequences
     working in either direction.
3. Extend model and live tests:
   - `src/linetest.nim`: empty-history forward failure, entry at oldest match,
     repeated `Ctrl-S` walking newer and stopping at newest, query narrowing
     from the oldest boundary, forward `Ctrl-G` cancel restoring a draft,
     forward `Enter` accept and submit, direction switching in both
     directions, UTF-8 forward query/scalar backspace, query overflow, and
     canonical-mode exit clearing forward state;
   - `tools/boot/test-tty.sh`: update the model summary regex for
     `forwardSearches`; add a live COM1 transcript that seeds two entries,
     enters forward search with `Ctrl-S`, narrows the query, advances to the
     newer match, and submits it with `Enter`, with exact status redraws and
     clean exit.
4. Update `docs/phase0-contract.md` and write
   `docs/tutorial/35-forward-incremental-history-search.md` from observed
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

`just check` is green; `just test-tty` model checks prove forward search
entry, advancing toward newer matches, query re-search from the oldest
boundary, direction switching, accept, cancel, failure, UTF-8 editing, and
overflow behavior, and its live COM1 transcript shows `Ctrl-S` forward search
accepted with `Enter` through the normal shell with clean exit; `just test-utf8`
and `just test-console` remain green.

### Verification checks

- Forward entry: `Ctrl-S` with history shows the oldest entry and
  `(i-search) '': <entry>`, increments `forwardSearches`, and does not modify
  the hidden draft; empty history renders `(failed i-search) '': `.
- Direction matching: typed ASCII/UTF-8 narrows the query and finds the oldest
  matching entry; repeated `Ctrl-S` walks newer entries and stops at the newest
  match; `Ctrl-R` from a forward match moves older and `Ctrl-S` from a reverse
  match moves newer, redrawing the appropriate prefix; a failed search stays
  failed in either direction.
- Accept/cancel: `Enter` loads and submits the matched entry (or the original
  draft on failure); `Ctrl-G` cancels, increments `searchCancels`, restores
  the edit line/cursor, and submits nothing; `Ctrl-C` raises SIGINT and
  discards search plus edit state; raw/canonical flag changes clear direction
  and query state.
- Display: exact echo bytes for forward/failed forward status, backspace-based
  cell redraws, old-tail blanking, and restoration on cancel/accept, including
  wide/UTF-8 scalars.
- Live shell: exact COM1 byte transcript for forward search narrowing and
  advancement accepted with Enter, shell output, clean `exit`, and no failure
  diagnostics.
- Regression: `test-utf8` and `test-console` stay green.

### Out of scope

- No smart-case or regex matching, search wrapping past either history end,
  forward search history, or searching a copy of the draft;
- No tab completion, history persistence across reboot, configurable keymap,
  or multi-row wrap-aware redraw; the status remains one terminal row and
  history is still the bounded 8-entry ring.

## Later

### Other later work

- Fast system-call path, FPU/XSAVE state, and SMP-safe descriptor/task/filesystem
  locking.
- Rename/link/symlink, permissions/ownership/timestamps, `rmdir`, journaling or
  crash-recovery for KATFS2, and block caching.
- Dynamic linking/ELF interpreters; environment strings and `argv[0]` synthesis.
