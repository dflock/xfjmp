# Performance suite

```sh
zig build bench                                    # micro-benchmarks of src/core
zig build -Doptimize=ReleaseSafe
perf/e2e.py zig-out/bin/xfjmp                      # end to end, in a private Xvfb session
perf/compare.py perf-baseline --base-optimize ReleaseSmall  # before and after (about 6 minutes)
```

Needs `xvfb xfwm4 xfconf xterm xdotool wmctrl dbus` (dbus-run-session) and Python 3.

- Everything is built ReleaseSafe, as xfjmp ships. It shipped as ReleaseSmall at first, so when comparing with a commit from then, pass `--base-optimize ReleaseSmall`.
- `compare.py` works on commits, so commit first. It fails if a hot-path median is worse by more than 5%, by more than 20 µs (2 µs for micro-benchmarks), and in every round. Daemon startup and memory are reported only.
- Both binaries run in one X session, alternating, pinned to their own cores. Idle-priority spinners stop those cores clocking down; without them, identical binaries differed by over 10%.
- Xvfb has no GPU or compositor, so this is xfjmp's own work plus X round-trips, not time until pixels reach a screen.
- The session has 13 Workspaces, 40 Windows and 300 `.desktop` files.

## Baseline

Tag `perf-baseline`, 2026-12-02, i7-6700K. Times in µs; the micro-benchmarks and `key-*` are per keystroke.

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

- The same commit on both sides: every median within 2%, nothing flagged.
- Head slowed on purpose by about 90 µs per key press: `key-jump`, `key-windows` and `key-workspaces` flagged, nothing else.
