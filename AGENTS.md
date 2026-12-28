# xfjmp

A keyboard-driven Workspace/Window switcher and application launcher for X11, in Zig. One binary is both the resident daemon and the short-lived client that sends it a command over a Unix socket. Speed is the main engineering goal, and low memory use the second: where they conflict, speed wins.

## Read first

- [GLOSSARY.md](GLOSSARY.md): before naming anything or writing prose. Code, comments, commits and docs use its terms, capitalised (Workspace, Window, Mode, Selection), and avoid the synonyms it lists.
- [plan.md](plan.md): before changing behaviour. It is the behavioural spec; update it in the same change, along with the README if users will notice.
- [docs/adr/](docs/adr/): before changing the daemon/client split or how the UI is drawn.
- [docs/spikes/0001-application-launching.md](docs/spikes/0001-application-launching.md): before changing how Applications are found or Launched.
- [docs/issues/](docs/issues/): before starting a feature or fix, and when asked to write an issue. Issues are numbered Markdown files here, not GitHub issues.
- [perf/README.md](perf/README.md): before measuring or claiming anything about speed or memory use.

## Layout

- `src/core/`: pure logic (matching, histories, `.desktop` parsing). It stays free of X and libc, so it can be unit-tested and fuzzed. Put new logic here when it can live without X.
- `src/mode.zig`: what each Mode lists, filtering it by the query, and the Selection. It doesn't talk to the desktop, so its unit tests cover most changes to how Modes behave.
- `src/daemon.zig`: the event loop, and acting on what the user chose; ties `mode.zig` to the desktop, `ui.zig`, `apps.zig` and `ipc.zig`.
- `src/ui.zig`: the popup's layout, and what each key does.
- `src/x11/`: everything that knows about X. `desktop.zig` is Workspaces and Windows (EWMH, xfconf), `popup.zig` the popup's window and drawing (Xlib, Xft), and `events.zig` turns X events into those of `src/event.zig`. Keep X types and calls in here; [Wayland](docs/issues/0005-wayland.md) may come one day.
- `src/sys.zig`: shared libc helpers, such as reading the environment, clocks and forking. Look here before calling libc for one of those.
- `src/c.h`: every C header, translated once and imported as `c`.
- `test/session.py`: the private Xvfb session shared by the integration tests and the perf suite.

## Checking a change

Commands and packages are in the README's Build section. `zig build test` always applies; then, by what you touched:

| Touched | Also run |
| --- | --- |
| `src/core/` | `zig build fuzz --fuzz=200K` |
| anything the daemon, client or UI does | `zig build integration` (one test: `-- --only redraw`) |
| memory ownership, or Xlib/Xft resources | `zig build valgrind` |
| opening a Mode, key presses, matching or drawing; what the daemon keeps in memory; libraries | `perf/compare.py <base commit>`, which compares commits, so commit first |

Run one `integration` or `valgrind` session at a time. Each has its own X display and directories, but when sessions overlapped, one timed out waiting for its own `xfwm4` to start, and none of its tests ran. If you see that, rerun those tests alone with `--only` before suspecting xfjmp.

Try the daemon out through the integration session. Running `xfjmp` directly acts on the user's real desktop, daemon and saved histories.

## Conventions

- The build ships as ReleaseSafe. Only the matcher's inner loop turns safety checks off, and Debug fuzzing covers it.
- The daemon must outlive failures: Windows vanish mid-request, allocations fail, and other X programs set bogus properties. Log the error and keep running with the old state.
- Core code that allocates gets a `checkAllAllocationFailures` test; core code that parses or loads outside input gets a `fuzz:` test.
- Background work, such as rescans, waits until no Mode is open. Only `Ctrl+R` rescans during one.
- New behaviour in the daemon or UI gets a `test_*` function in `test/integration.py`.
- Look and feel are compile-time constants at the top of `src/ui.zig`; there is no config file.
- Prose, including comments, is short, plain English that explains why.
