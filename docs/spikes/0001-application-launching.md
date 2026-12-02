# Spike: Application launching

Status: decided (see "Decisions" at the end), nothing built yet. Measured 2026-12-02 on an i7-6700K (Xubuntu, Xfce) with a ReleaseFast build.

## Question

What would it take for xfjmp to launch applications as well as switch to Windows and Workspaces? The hard rule is that switching must not get slower. Only daemon startup may cost more.

## Summary

- **Cheap enough to do.** On this machine, scanning and parsing every `.desktop` file takes about **3 ms**. The parsed list is about **45 KiB**. Ranking the applications on each keystroke costs **12–90 µs**, depending on which fields are matched (details below).
- **A startup flag isn't needed.** The daemon can scan once when it starts, which costs 3 ms. After that it keeps the list in memory and rescans only when an `applications/` directory changes (inotify) or when you press `Ctrl+R`. The hotkey never triggers a scan.
- **Opening Jump Mode doesn't need to get slower at all.** With an empty query, Applications appear only as an empty "Applications" heading with no rows to rank, so opening does today's work plus drawing one more row. The cost only appears once you type, and it can be held at today's level by matching on the Name field only (see "Matching cost").
- **Build the perf suite first** and record today's baseline. Then build launching on top of it, so every step can be compared with before.

## Measurements

These came from a throwaway program that timed the real `match.rank`; it no longer exists. The rank times are the best of 200 runs per query, averaged over 16 queries, against made-up Workspace and Window names. The benchmarks below replace them.

| What | Result |
| --- | --- |
| `.desktop` files under `$XDG_DATA_HOME` and `$XDG_DATA_DIRS` | 411 found (`/usr/share` is listed twice in `XDG_DATA_DIRS`), giving **143** listable apps after deduplication and `NoDisplay`, `Hidden`, `OnlyShowIn` and `NotShowIn` filtering |
| Scan and parse with a warm page cache, 50 runs | median **2.9 ms**, min 2.4 ms, max 5.8 ms |
| Scan and parse with a cold cache (right after login) | not measured: it needs root to drop caches. Probably tens of ms on an SSD |
| App list in memory | ~45 KiB (the daemon's RSS today is 9.5 MiB) |
| `rank` per keystroke, today's Jump Mode (13 Workspaces + 40 Windows) | mean **11 µs**, worst 25 µs |
| `rank` per keystroke, apps matched on Name only | mean **12 µs**, worst 27 µs |
| … on Name + GenericName | mean 20 µs, worst 44 µs |
| … on Name + GenericName + Keywords | mean 59 µs, worst 130 µs |
| … on those + the desktop file ID | mean 90 µs, worst 195 µs |

At 60 Hz one frame is 16.7 ms, so even the worst case above (0.2 ms) is about 1% of a frame. But per keystroke, ranking with all fields is roughly 8 times what Jump Mode does today. The perf suite should keep that cost in check (see "Performance test suite").

## Design

### Where Applications show up

- **Jump Mode** gets a third section, **Applications**, placed after Workspaces and Windows.
  - With an empty query, it is a heading with no rows. Its dim note reads `type to search`, like the Workspaces heading's `5 of 13 · type to search all`, so the feature is easy to discover. No Applications are ranked, so opening costs only one more row to draw.
  - It is last so that a running Firefox (under Windows) ranks above launching a new one (under Applications). That makes switching to something already open the default.
  - Two existing rules need adjusting:
    - **Headings:** today a heading is drawn only above a non-empty section. That needs an exception for a section marked "show heading when empty".
    - **Default Selection:** on an empty query it is "the 2nd entry of the last section". With an empty Applications section last, that would find nothing. It needs to become the 2nd entry of the last *non-empty* section, which is still the Previous Window.
  - With many Windows, the heading sits below the visible rows. You see it when you scroll to the end, or as soon as you type.
- **Launch Mode** (`xfjmp launch`) is a new Mode that lists only Applications.
  - With an empty query, it lists recently launched Applications first, then the rest A–Z.
  - It has no default hotkey, like Window Mode.

Each row shows the Name, dimmed by the GenericName or the desktop file ID. Icons are out of scope; they would need image loading and decoding, which was ruled out earlier (option F in the mockups).

### Finding Applications (the Freedesktop Desktop Entry spec)

- **Directories:**
  - Search `$XDG_DATA_HOME/applications`, then each `$XDG_DATA_DIRS/applications`, in order.
  - Remove repeated directories (this machine lists `/usr/share` twice).
  - Recurse into subdirectories. Follow symlinks, because Flatpak exports are symlinks. Handle `DT_UNKNOWN` with `fstatat`.
- **Desktop file ID:** the path relative to `applications/`, with `/` replaced by `-`. The first directory that has a given ID wins, even if that entry is `Hidden` there, which is how users hide system apps.
- **Group:** read only `[Desktop Entry]`. Desktop Actions (for example "New Private Window") are out of scope for v1. 23 entries here have them.
- **Keys:**
  - `Type=Application`, `Name`, `GenericName`, `Keywords`, `Exec`, `TryExec`, `NoDisplay`, `Hidden`, `OnlyShowIn`, `NotShowIn` and `Terminal`.
  - Skip an entry whose `TryExec` isn't on `PATH`. That costs one `access()` per entry using it; it wasn't in the spike timing, but it's cheap.
- **Localised names:** pick `Name[lang_COUNTRY]`, then `Name[lang]`, then `Name`, from `LC_MESSAGES`. 82 files here have localised names.
- **Desktop name:** compare `OnlyShowIn` and `NotShowIn` against `$XDG_CURRENT_DESKTOP` (`XFCE`), not a hard-coded value.

### Keeping the list fresh, off the hot path

- **At daemon startup:**
  - Scan once, which takes about 3 ms warm.
  - The daemon already starts at login through autostart, so this happens long before the first hotkey press. If the first hotkey press starts the daemon instead, that one press waits about 3 ms longer.
  - So the proposed "reload" flag would only save those 3 ms once per login, which doesn't justify another option.
- **inotify:**
  - Add one inotify fd to the daemon's existing `poll()` set. Watch every `applications/` directory and subdirectory for create, delete, move, close-after-write and delete-self events. inotify isn't recursive, so new subdirectories have to be added as they appear.
  - Rescan only after 500 ms with no further changes. `apt` and `flatpak` touch many files in a burst, and the existing `poll` timeout can provide the delay.
  - While nothing changes, this costs nothing: the fd just sits in the set.
  - A directory that doesn't exist yet (for example a new Flatpak) isn't watched. `Ctrl+R` covers that case, and so does the next login.
- **`Ctrl+R` while a Mode is open:** rescan now, then rebuild the open Mode's rows and keep the query.
- **Never rescan while a Mode is open**, apart from `Ctrl+R`. The open Mode's rows point at the app list, so an inotify rescan waits until the Mode closes. The new list replaces the old one between Modes, much like how each Mode already takes its own snapshot of Windows and Workspaces.

### Launching

- **Recommended for v1: run `gio launch <path-to-.desktop>`.** It comes with GLib, which every Xfce system has (`libglib2.0-bin`).
  - It handles the hard parts correctly: `Exec` field codes and quoting, `Terminal=true`, `Path=`, D-Bus activation and startup notification.
  - It costs a process start of a few tens of ms, but that happens after the popup has closed, so you don't wait for it.
- **Alternative: parse `Exec` ourselves** and run the program directly. That means no extra process and no runtime dependency.
  - We would have to implement the spec's quoting rules and field-code removal.
  - `Terminal=true` (5 entries here) would need `exo-open --launch TerminalEmulator`.
  - Worth doing later only if `gio launch` measurably bothers you.
- **Either way, the child must be detached properly:**
  - Double-fork with `setsid`, the same way the client starts the daemon, so the app isn't a child of the daemon and leaves no zombies.
  - Close the X and socket fds, which are already `CLOEXEC`.
  - **Reset SIGPIPE to default.** The daemon ignores SIGPIPE, and an ignored signal stays ignored across `exec`, so every launched app would otherwise inherit that.
- **Where it opens:** the app opens on the current Workspace. A "launch on Workspace X" option is out of scope.
- **Application History:** recently launched desktop file IDs, kept in recency order like Workspace History. It would be saved next to `workspace-history`, so Launch Mode's ordering survives restarts. With a query, recency only breaks ties, as in the other Modes.

### Matching cost

The cost depends on which fields are matched, so this is the main decision. Options, cheapest first:

1. **Name only:** costs about the same as today. But a search for "browser" or "editor" won't find apps by their GenericName or Keywords.
2. **Name + GenericName:** +9 µs mean. Finds "Web Browser" and "Text Editor".
3. **Name + GenericName + Keywords:** +48 µs mean. This is how most launchers match. Keywords are long, semicolon-separated lists, which is where the time goes.

Ways to reduce that cost, independent of which fields are chosen:

- **Re-score only the previous matches** when the new query extends the old one, which is what typing does. Adding a character can only remove matches, never add them, so this is safe. Not measured yet: the spike's loop for this overwrote its own input, so its figure was discarded. Backspace or a paste still triggers a full re-rank.
- **Reject non-matches before the DP.** `scoreTerm` runs the full DP even on fields that don't contain the term as a subsequence, and most don't. A linear check first should make every Mode faster than today, not just Applications. Not measured yet.
- **Lowercase the fields once at scan time**, instead of calling `toLower` on every comparison. Not measured.
- **Keywords as a fallback:** match Name + GenericName first, and try Keywords only for apps that didn't match on those.

The recommendation is option 3 plus re-scoring only the previous matches, then confirming the result with the perf suite. If that fails the budget below, fall back to option 2.

## Performance test suite

The suite is built and committed before any launching code, so its first run records today's numbers as the baseline.

### 1. Micro-benchmarks: `zig build bench`

- **Build:** a ReleaseFast binary that runs `src/core` code against fixed inputs checked into the repo:
  - `testdata/applications/`: about 300 synthetic `.desktop` files, generated by a script so the content is deterministic and has no licensing questions.
  - Fixed Workspace and Window name lists sized like real use, at 13 and 40 entries.
- **Benchmarks:**
  - `rank` for each Mode's candidate set, over a fixed list of keystroke sequences.
  - Scanning and parsing the fixture directory.
  - Building the Mode (snapshot and the first refilter) from fixture data, without X.
- **Method:** warm up first, then N runs. Report the median and p95 as JSON lines.

### 2. End-to-end timing in Xvfb: `perf/e2e.sh`

- **Instrument the daemon:**
  - Add timing that is compiled in but does nothing unless `XFJMP_TRACE=<file>` is set.
  - It records monotonic timestamps for request received → first frame drawn, and for key press received → frame drawn.
  - When tracing, it calls `XSync` after drawing so "drawn" means the X server has finished. Without tracing, nothing changes.
- **Script:**
  - Start Xvfb with xfwm4 on a spare display, with a private D-Bus session, `HOME`, XDG config/state directories and runtime directory, so it can't touch the real xfconf settings or Workspace History.
  - Create W Workspaces and K xterms with fixed titles.
  - Point `XDG_DATA_DIRS` at `testdata/`.
  - Then 100 times over: open Jump Mode, type "firefox" one character at a time, press Esc. Do the same for Workspace, Window and Launch Mode.
- **Also record:**
  - The client round-trip, using `hyperfine -N 'xfjmp toggle'`.
  - The daemon's RSS from `/proc`.
  - The time from daemon start until it accepts its first connection, which is where the scan's cost shows up.

Xvfb has no GPU or compositor, so this measures xfjmp's own CPU and X round-trips, not when pixels reach your screen. That's what a regression test should isolate.

### 3. Before and after: `perf/compare.sh <base-ref> [<head-ref>]`

- Build both refs with ReleaseSmall, each in its own `git worktree`.
- Run their benches and e2e runs alternately (A B A B …) so machine noise affects both equally.
- Print a table of medians, p95s and the change for each.
- Exit non-zero if a hot-path number (open, keystroke or client round-trip) gets worse by more than **5% *and* more than 50 µs**. Requiring both keeps noise on tiny numbers from failing the run.

Daemon startup time is reported but doesn't fail the run, since startup is the one place that may get slower.

## Terms

These are now in [GLOSSARY.md](../../GLOSSARY.md):

- **Application**: something you can launch, as described by a `.desktop` file. A Window's dim "app" column today is the X class name, not an Application. Keep the two apart: a Window belongs to a running program, while an Application is something you can start.
- **Launch**: starting a new instance of an Application. *Avoid*: run, open (Jump Mode "opens", Enter "switches").
- **Launch Mode**: lists only Applications.
- **Application History**: recently launched Applications, most recent first.

## Plan, in order

1. **Perf suite and baseline:** add `zig build bench`, `perf/e2e.sh`, `perf/compare.sh`, the testdata generator and the `XFJMP_TRACE` timing. Commit, and record the baseline.
2. **Application scan (`src/core/desktop_entry.zig`, `src/apps.zig`):**
   - Parse entries and pick localised names, with unit tests for the spec's edge cases.
   - Scan at daemon startup.
   - Run `compare.sh`; only daemon startup should change.
3. **Launch Mode, `gio launch` and Application History:** run `compare.sh`; Jump, Window and Workspace Mode must not change at all.
4. **Applications in Jump Mode**, including the empty `type to search` heading, with the chosen fields and re-scoring only the previous matches: run `compare.sh`, which checks the per-keystroke budget.
5. **inotify refresh and `Ctrl+R`.**

## Decisions (agreed 2026-12-02)

1. Applications appear in both Jump Mode and a separate Launch Mode. In Jump Mode, with an empty query, there is an empty "Applications" heading reading `type to search`.
2. Match on Name, GenericName and Keywords, re-scoring only the previous matches as you type. If that doesn't fit the perf budget, drop Keywords.
3. No run-or-raise: Enter on an Application always launches it. Windows are listed above Applications, so an open Window is already the first match.
4. Launch with `gio launch` in v1.
5. No "reload at login" CLI flag. The daemon scans at startup, then on inotify changes and `Ctrl+R`.
