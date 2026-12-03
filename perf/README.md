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

  It reports daemon startup and memory, but they cannot fail the comparison.
- Both binaries run in one X session. They alternate, pinned to their own cores. Idle-priority spinners stop those cores from clocking down. Without the spinners, identical binaries differed by over 10%.
- Xvfb has no GPU or compositor, so the times cover xfjmp's own work plus X round-trips. They do not include the time until pixels reach a screen.
- The session has 13 Workspaces, 40 Windows and 300 `.desktop` files.

## Baseline

Tag `perf-baseline`, 2026-12-02, i7-6700K. Times are in µs. The micro-benchmarks and `key-*` are per keystroke.

| | median | p95 |
| --- | ---: | ---: |
| rank-workspaces (13) | 3.5 | 3.8 |
| rank-windows (40) | 42.0 | 45.7 |
| rank-apps (300, not yet used by xfjmp) | 519.9 | 536.0 |
| open-jump | 4833 | 6695 |
| open-windows | 4796 | 6584 |
| open-workspaces | 4784 | 5729 |
| key-jump | 288 | 525 |
| key-windows | 283 | 581 |
| key-workspaces | 224 | 464 |
| client | 1715 | 2343 |
| daemon startup to first frame | 27697 | 28346 |
| RSS (KiB) | 8860 | |

## Checks on the suite itself

- With the same commit on both sides, every median was within 2% and the suite flagged nothing.
- With head slowed on purpose by about 90 µs per key press, the suite flagged `key-jump`, `key-windows` and `key-workspaces`, and nothing else.
