# 33. Word Motion and the Kill Ring

Imagine you type `echo one two`, remember you wanted `echo one three`, and want
to replace just `two`. Typing `Ctrl-W` works, but it erases backward from the
cursor; when your cursor is at the end of the line there is no forward word
command to delete `two` in place, and no way to move the cursor across a word
instead of one character at a time. Worse, after two kills the earlier text is
gone: Ctrl-Y can restore only the most recent kill, and there is no way to
recover a kill you made two commands ago.

A canonical line editor solves both problems with the same small idea. Words
are runs of scalars separated by whitespace, so motion and deletion can share
one pair of boundary scanners. Kills are not thrown away; they go into a
bounded ring of strings, and a yank remembers exactly which part of the edit
line it inserted so a follow-up yank-pop can swap that piece for an older
entry. This milestone adds Alt-B/F and Ctrl-Left/Right word motion, Alt-D
forward word kill, an 8-entry kill ring with same-direction kill coalescing,
and Alt-Y yank-pop rotation. The previous single `killBuf` becomes a ring, and
Ctrl-W/Ctrl-U/Ctrl-K/Ctrl-Y keep their compact end-of-line echo and existing
audit behavior.

## One word boundary for motion and killing

`src/line.nim` stores each scalar's codepoint in `EditScalar` (`src/line.nim:65`)
so word classification never re-decodes the edit bytes. Two helpers define the
only word rule in the editor:

- `wordStartBefore()` (`src/line.nim:279`) walks left over whitespace scalars
  and then left over non-whitespace scalars, returning the scalar index at the
  start of the word before the cursor.
- `wordEndAfter()` (`src/line.nim:289`) walks right over whitespace and then
  right over non-whitespace scalars, returning the scalar index after the next
  word.

Both use `isSpaceScalar()`, which treats ASCII spaces/tabs/newlines and the
common Unicode spaces `U+00A0` and `U+3000` as whitespace; every other scalar
is part of a word. That keeps behavior consistent with milestone 32's Ctrl-W:
a wide scalar such as `中` is one scalar in a word and contributes two display
cells, while combining marks stay width-0 scalars that travel with the base
word.

The command layer is thin. `wordLeft()` and `wordRight()` (`src/line.nim:613`
and `:624`) compute the target scalar index and call the existing
`moveCursorTo()`, so word motion uses the same bounded redraw, `\b` cell
movement, `cursorMoves` accounting, and kernel-cancellation cleanup as Left
and Right. They add `wordMoves` only when the cursor actually moves. At the
line boundary the target equals the cursor and the command is a silent no-op.
Backward word erase and forward word kill call the same two scanners:

```text
  "one two three", cursor at end (13)
  Alt-B: wordStartBefore(13) -> 8   -> cursor before "three"
  Alt-B: wordStartBefore(8)  -> 4   -> cursor before "two"
  Alt-F: wordEndAfter(4)     -> 7   -> cursor after "two"
  Alt-F: wordEndAfter(7)     -> 13  -> cursor at end
```

## Two escape forms, one command

Terminals disagree about how to encode Alt and Ctrl-Left/Right. In xterm-style
terminals Alt-B is simply `ESC` followed by `b`; Ctrl-Left is a CSI sequence
with a modifier parameter, `ESC [ 1 ; 5 D`. The escape state machine in
`src/line.nim` previously understood only a single numeric CSI parameter and
treated `;` as an overflow. It now keeps a second parameter (`escParam2`,
`escHasParam2`, `escInParam2` in `src/line.nim:88`) and parses up to two
numeric fields. `handleEscapeByte()` (`src/line.nim:836`) recognizes:

| Input | Command |
| :--- | :--- |
| `ESC b`, `ESC f` | `wordLeft`, `wordRight` |
| `ESC d` | `killWordAfterCursor` (Alt-D) |
| `ESC y` | `yankPop` (Alt-Y) |
| `CSI 1;5D`, `CSI 1;5C` | `wordLeft`, `wordRight` (Ctrl-Left/Right) |
| `CSI 1;3D`, `CSI 1;3C` | same word motion with the Alt modifier |

Overflowed or malformed CSI sequences still fall through to `escapesIgnored`
without inserting payloads. An unknown Alt key still replays its printable byte
as ordinary input, preserving the old lone-ESC recovery; only the four bound
Alt keys are consumed. Because the escape parser is bounded and state-based,
a truncated sequence canceled by Enter or Ctrl-C still replays those control
bytes so the line is submitted or signalled normally.

## Kills remember more than one phrase

Every kill now goes through one shared path, `applyKill()` (`src/line.nim:365`):
capture the exact UTF-8 bytes of a scalar range with `captureKillRange()`
(`src/line.nim:299`), remove the range, then hand the captured bytes and a
direction to `recordKill()` (`src/line.nim:315`). Ctrl-W and Ctrl-U are
backward kills; Ctrl-K and Alt-D are forward kills. The single `killBuf` is
replaced by a fixed ring in `LineDiscipline` (`src/line.nim:100`):

```text
  killRing[0..7]   each entry up to LineHistorySize (256) bytes
  killRingLen[0..7]
  killRingCount    how many entries are live (0..8)
  killRingNewest   index of the newest entry
```

`recordKill()` first checks whether the previous command was a kill in the same
direction (`killChainDir`, `src/line.nim:104`). If so, and the bytes fit in the
existing entry, it merges instead of pushing a new entry:

```text
  backward kills (Ctrl-W, Ctrl-U):          forward kills (Ctrl-K, Alt-D):
  "one two three"                           "one two three", cursor 0
    Ctrl-W -> newest "three"                  Alt-D -> newest "one"
    Ctrl-W -> "two " prepends                 Alt-D -> " two" appends
              newest "two three"                        newest "one two"
```

The prepend is a shifted copy to the right because the newly killed text
precedes the older text in line order; the append writes past the old length.
If the merged bytes would exceed the entry bound, the kill becomes a fresh ring
entry instead. Any non-kill command breaks the chain: printable insertion,
Backspace/Delete, cursor and word motion, history recall, yank/yank-pop,
submission, Ctrl-C/Ctrl-Z, and leaving canonical mode all call
`breakKillChain()` or reset the editing state. So repeated Ctrl-W commands
coalesce, but Ctrl-W, moving the cursor, then Ctrl-W produces two entries.

Pushing a new entry advances `killRingNewest` modulo 8 and overwrites the
oldest entry once eight entries exist. Entries survive line submission until
`lineInit()`; the ring is like the history ring in that way, but it is separate
memory and has its own newest pointer.

## Yank, replace, repeat

Ctrl-Y (`yank()`, `src/line.nim:468`) copies the newest ring entry into a
temporary array, inserts it all-or-nothing at the cursor through
`insertTextAtCursor()` (`src/line.nim:450`), and records the scalar range it
just inserted in `yankStart`/`yankEnd` plus `yankIndex = 0`. If the insertion
would overflow the line, the whole entry is rejected, `overflows` increments,
and no part of the entry or yank state is committed.

Alt-Y (`yankPop()`, `src/line.nim:487`) works only while that yank is still
active. It computes the next older ring age, copies that entry, and checks
whether replacing the old yanked scalar range with the new entry would fit:

```text
  line:  "xalpha"   yanked range: "alpha" (5 scalars, 5 bytes, age 0)
  Alt-Y: "xbeta"    remove "alpha", insert age 1 "beta"
  Alt-Y: "xgamma"   remove "beta", insert age 2 "gamma"
  Alt-Y: "xalpha"   remove "gamma", insert age 0 "alpha" (wrap)
```

The capacity check is done before touching the line: current bytes minus the
old yanked bytes plus the replacement bytes, plus the newline byte, must not
exceed `LineEditSize`; scalar count must also fit. If it does not, `overflows`
increments and the line, cursor, and yank position remain exactly as they were.
On success it removes the old yank with `removeRange()`, inserts the new entry
with `insertDecodedAtCursor()` (`src/line.nim:434`), updates `yankEnd` to the
cursor, redraws once, advances `yankIndex`, and counts `yankPops`. A suffix
after the yanked text is untouched because only `[yankStart, yankEnd)` is
replaced.

The yank itself breaks the kill chain, and any typing or motion breaks the yank
sequence, so a stray Alt-Y after editing is a no-op. This is a bounded ring,
not a persistent clipboard: Alt-Y cycles through at most the eight most recent
kills and wraps back to the newest after the oldest.

## Seeing it work

`src/linetest.nim` keeps the pure model tests in small per-feature functions so
each `LineDiscipline` object lives on its own stack frame; `testModel()` adds
the new suites alongside the existing canonical, UTF-8, cursor, history, and
kill/yank tests. The new coverage includes:

- `testWordMotion()` (`src/linetest.nim:599`): Alt-B/F and Ctrl-Left/Right on
  `one two three`, boundary no-ops, display-cell redraw with a wide scalar
  `A中B`, and exact echo bytes checked by `expectRedrawEcho()`;
- `testWordKillAndCoalescing()` (`src/linetest.nim:662`): forward Alt-D kills
  coalescing `one` + ` two` into `one two`, backward Ctrl-W kills prepending
  `two ` before `three`, and one-entry Alt-Y no-op;
- `testKillRingAndYankPop()` (`src/linetest.nim:706`): three-entry rotation
  newest-to-oldest and wrap, break-on-typing, mid-line yank-pop preserving a
  suffix, and motion breaking coalescing;
- `testKillRingBound()` (`src/linetest.nim:767`): nine kills retain only the
  newest eight entries and wrap at entry age 8;
- `testYankPopOverflow()` (`src/linetest.nim:795`): an oversized Alt-Y
  replacement rejects whole and leaves the prior yanked line intact.

The live COM1 section of `tools/boot/test-tty.sh` adds two shell transcripts.
The first uses Ctrl-Left (`\x1b[1;5D`) and Alt-D (`\x1b d`) to move before
`two`, kill it forward, and type `three`:

```text
host sends:  echo one two <Ctrl-Left> <Alt-D> three <NL>
serial out:  echo one two
             (\x08) x12
             echo one two
             (\x08) x3
             (\x08) x9
             echo one 
             (space) x3
             (\x08) x3
             three
             one three
             katana:/>
```

The second builds two kills, yanks the newest, and uses Alt-Y to rotate to the
older one before executing it:

```text
host sends:  echo gamma <Ctrl-U> echo beta <Ctrl-U> <Ctrl-Y> <Alt-Y> <NL>
serial out:  echo gamma
             (\x08 \x08) x10
             echo beta
             (\x08 \x08) x9
             echo beta
             (\x08) x9
             echo gamma
             gamma
             katana:/>
```

Here `(\x08 \x08)` is the compact `\b \b` from `eraseBackspaces` queued by
`tty.nim`; `(\x08) xN` is the bounded redraw moving left from the old cursor
column, reprinting the new line, blanking old tail cells when needed, and
returning to the new cursor. The observed test output was:

```text
$ just test-tty
  ok    model: canonical line discipline, flags, Ctrl-C/D, ttyprobe attrs/signals (build/serial-tty-model.bin)
  ok    live: canonical editing, Ctrl-D/Ctrl-C, child signal 130, raw mode, flag restore (build/serial-tty-live.bin)
tty: all variants passed
```

The model summary now carries the four new audit counters:

```text
TTY: summary lines=60 erases=7 interrupts=3 eofs=2 termios=7 signals=3 kills=2 utf8Invalid=7 cursorMoves=43 historyRecalls=17 escapesIgnored=6 wordErases=9 tailKills=1 yanks=10 wordMoves=10 wordKills=2 killCoalesces=3 yankPops=12
```

## What was verified and what was not

Verified under QEMU/OVMF with the freestanding build:

- pure model: exact redraw bytes for Alt-B/F and Ctrl-Left/Right motion on
  ASCII and wide scalars, boundary no-ops, Alt-D forward word kill, backward
  prepend and forward append coalescing, eight-entry ring replacement and
  wraparound, Ctrl-Y/Alt-Y replacement of only the yanked range with suffix
  preservation, yank-pop no-ops, all-or-nothing overflow rejection, and
  chain-breaking on motion and typing;
- live shell: exact COM1 byte transcripts for Ctrl-Left/Alt-D word editing and
  Ctrl-Y/Alt-Y kill-ring replacement, shell outputs, clean `exit`, and no
  failure diagnostics;
- regression: `just check`, `just test-utf8`, and `just test-console` passed
  alongside `just test-tty`; `just check` rebuilt the ELF and boot smoke test
  with all ELF contract checks green.

Not implemented or verified:

- no word-wise selection, shifted word motion, incremental search (`Ctrl-R`),
  tab completion, or persistent history/kill ring across reboot;
- no grapheme-cluster segmentation: combining marks remain separate width-0
  scalars and word classification is whitespace-delimited;
- no multi-row wrap-aware redraw; the editor still assumes the edit line fits
  on one terminal row, and raw mode stays byte-exact passthrough;
- no user-configurable keymap; the Alt keys and CSI modifier forms above are
  fixed, and an unlisted Alt combination still replays its printable byte.

## Summary

1. `src/line.nim` replaces the single kill buffer with an 8-entry bounded kill
   ring and adds a kill-chain direction plus active yank range; all non-kill
   commands break the chain.
2. Alt-B/F and Ctrl-Left/Right move by whitespace-delimited scalar runs using
   existing bounded redraw; Alt-D kills the next word forward, and same-
   direction consecutive kills coalesce (backward prepend, forward append).
3. Ctrl-Y yanks the newest entry and records its range; Alt-Y rotates through
   older entries by replacing only that range, rejecting oversized replacements
   whole. Model and live COM1 tests plus four audit counters cover the path.

## Things to try

- Type `one two three`, press Ctrl-W twice, then Ctrl-Y. What exactly is in the
  newest ring entry, and why did the bytes come out as `two three` rather than
  `three two`?
- Put the cursor at the start of `one two three`, press Alt-D twice, then type
  a new word and press Ctrl-Y. Which two words are appended into one entry?
- Build kills `gamma`, then `beta`, then `alpha`; press Ctrl-Y and Alt-Y three
  times. Where does the fourth Alt-Y go, and what does the cursor do when the
  replacement changes length?
- Fill a line to 252 `x` bytes, kill `hi`, yank it, then press Alt-Y after
  killing a 250-byte entry. Which counter advances, and why does the line stay
  at 254 bytes?
