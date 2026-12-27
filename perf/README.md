# Performance suite

```sh
zig build bench                                    # micro-benchmarks of src/core
zig build -Doptimize=ReleaseSafe
perf/e2e.py zig-out/bin/xfjmp                      # end to end, in a private Xvfb session
perf/compare.py perf-baseline --base-optimize ReleaseSmall  # before and after (about 6 minutes)
```

The suite needs Python 3 and these packages: `xvfb xfwm4 xfconf xterm xdotool wmctrl dbus` (for dbus-run-session).

- The suite builds everything as ReleaseSafe, which is how xfjmp ships. At first, xfjmp shipped as ReleaseSmall. To compare with a commit from then, pass `--base-optimize ReleaseSmall`.
- `compare.py` works on commits, so commit first. It fails if a hot-path median meets all of these conditions:
  - It is worse by more than 5%.
  - It is worse by more than 20 µs (2 µs for micro-benchmarks).
  - It is worse in every round.

  It also reports daemon startup, the Application scan and `first-mixed`, but they cannot fail the comparison.
- It also fails if the daemon uses more memory in every round, by more than these limits:
  - `own-memory-kib`: 64 KiB. This is the memory that belongs to the daemon alone (`RssAnon`), such as its heap. It is the number to keep small. It varies by up to about 40 KiB between runs, so the limit is tight. In December 2026 it was about 2300 KiB.
  - `rss-kib`: 5%. This is everything resident, as `top` shows it. Most of it is libraries, fonts and locale data, whose pages are mostly shared with other programs. It varies by over 100 KiB, and system updates change it. The limit is there to catch costs such as a new library.

  If a change is worth more memory than that, say so in its commit message.
- The `mixed` numbers are for Window Mode when every title has characters that the main font lacks. `first-mixed` is the first such opening, which loads the other fonts. `own-memory-mixed-kib` is the daemon's own memory with those fonts open, with the same limit as `own-memory-kib`. All the other end-to-end numbers use ASCII titles only.
- Many small rises can each stay under the limits. To see their sum, compare with an older commit.
- `compare.py` measures memory after a fixed amount of use. `zig build integration -- --only memory` checks that it doesn't keep growing.
- Both binaries run in one X session. They alternate, pinned to their own cores. Idle-priority spinners stop those cores from clocking down. Without the spinners, identical binaries differed by over 10%. They must yield: on Linux 7.0, spinners that did not yield made `open-jump` take 450 ms instead of 5.
- Xvfb has no GPU or compositor, so the times cover xfjmp's own work plus X round-trips. They do not include the time until pixels reach a screen.
- The session has 13 Workspaces, 40 Windows and 300 `.desktop` files.

## Results

Measured on 2026-12-03 on an i7-6700K. Times are in µs. The `rank-*`, `narrow-*` and `key-*` times are per keystroke.

- Baseline is the tag `perf-baseline`, built as ReleaseSmall, which is how xfjmp shipped then. It has no Applications.
- Current is `9d2f557`, built as ReleaseSafe. It launches Applications, and its `key-jump` covers them too.

The two columns come from different runs of `compare.py` on the same evening, with a browser open. In the run that compared these two commits directly, the suite flagged nothing.

| | baseline median | baseline p95 | current median | current p95 |
| --- | ---: | ---: | ---: | ---: |
| rank-workspaces (13) | 3.5 | 3.8 | 0.5 | 0.5 |
| rank-windows (40) | 42.1 | 44.4 | 5.6 | 6.3 |
| rank-apps (300) | 519.6 | 536.7 | 59.7 | 63.0 |
| narrow-windows (40) | | | 2.9 | 3.1 |
| narrow-apps (300) | | | 42.8 | 46.6 |
| scan-apps (300), not gated | | | 2967 | 3239 |
| open-jump | 4810 | 6027 | 4817 | 6045 |
| open-windows | 4840 | 6652 | 4838 | 5864 |
| open-workspaces | 4780 | 6594 | 4788 | 5694 |
| open-launch | | | 695 | 924 |
| key-jump | 294 | 477 | 124 | 456 |
| key-windows | 295 | 483 | 53 | 322 |
| key-workspaces | 233 | 384 | 51 | 235 |
| key-launch | | | 127 | 493 |
| client | 1747 | 2104 | 1805 | 2092 |
| daemon startup to first frame, not gated | 25845 | 31247 | 30047 | 33263 |
| RSS (KiB), not gated | 8812 | | 9474 | |

- `rank-*` ranks the whole list for each key. `narrow-*` ranks only what matched the query so far, as a Mode does.
- `scan-apps` is the time to read the `.desktop` files. This happens at startup, when they change and on `Ctrl+R`, and not while a Mode opens.

## Checks on the suite itself

These were done when the baseline was recorded (`997cff4`), before Launch Mode.

- With the same commit on both sides, every median was within 2% and the suite flagged nothing.
- With head slowed on purpose by about 90 µs per key press, the suite flagged `key-jump`, `key-windows` and `key-workspaces`, and nothing else.
