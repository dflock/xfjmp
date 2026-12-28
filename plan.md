# xfjmp plan

A small, fast, keyboard-driven Workspace and Window switcher, and application launcher, for Xfce (X11, xfwm4) and other X11 desktops with an EWMH window manager. See [GLOSSARY.md](GLOSSARY.md) for terminology and [docs/adr/](docs/adr/) for key decisions.

## Shape

- A single Zig binary that runs as a **resident daemon** plus a **short-lived client**: `xfjmp [jump|windows|workspaces|launch|toggle]` (`jump` when no command is given). The client sends one command over a Unix socket in `$XDG_RUNTIME_DIR` ([ADR 0001](docs/adr/0001-resident-daemon-with-socket-client.md)).
- The daemon starts at login from an Xfce autostart entry (`~/.config/autostart/xfjmp.desktop`). If no daemon is running, the client starts one.
- The UI is drawn by hand with **Xlib + Xft**, not Nuklear ([ADR 0002](docs/adr/0002-xlib-xft-not-nuklear.md)).
- **No config file in v1.** Font, colours and size are compile-time constants. Keybindings live in Xfce keyboard shortcuts.

## Default hotkeys (set in Xfce)

| Hotkey              | Command            |
| ------------------- | ------------------ |
| `Super+Space`       | `xfjmp jump`       |
| `Super+Shift+Space` | `xfjmp workspaces` |
| `Super+grave`       | `xfjmp toggle`     |

Window Mode (`xfjmp windows`) and Launch Mode (`xfjmp launch`) have no default hotkey; bind one if you want it.

While a Mode is open, `Tab` / `↓` / `Ctrl+N` move the Selection down, and `Shift+Tab` / `↑` / `Ctrl+P` move it up. `Page Down` / `Page Up` move it by a page (the visible rows, less one for overlap). The Selection stops at the first and last entries; it doesn't wrap around.

## Behaviour

### Toggle

- Switches to the Previous Workspace without showing any UI.
- Does nothing if there's no history yet.
- If the Previous Workspace has been deleted, falls through to the next entry in Workspace History.
- Switching to a Window on another Workspace counts as a Workspace visit, so Toggle afterwards goes back to where you came from.

### Workspace Mode

- Ordered by Workspace History (most recently visited first).
- Each row shows the Workspace name, its Xfce number (1-based) and a dim list of the apps on it, e.g. `Minecraft · 3 · firefox, prismlauncher`.
- Filtering matches the Workspace name only.
- `Enter` switches to the Selection. `Shift+Enter` creates a new Workspace named after the query and switches to it. Plain `Enter` never creates one. xfwm4 is asked through xfconf, and other window managers through EWMH. If no Workspace appears within 2 seconds, the request is dropped.

### Jump Mode (the default)

- Lists Workspaces, Windows and Applications together, under "Workspaces", "Windows" and "Applications" headings, in that order. Headings are never selectable, and a heading with no matches below it is hidden.
- Each section is filtered and ranked on its own, so matches never compete across kinds. With an empty query each section is in its most-recently-used order.
- With an empty query, only the 5 most recently visited Workspaces are listed, so the Windows section stays in view. Typing searches all Workspaces. When the list is cut short, the heading says so, e.g. `Workspaces  5 of 13 · type to search all`.
- With an empty query, no Applications are listed. Their heading still appears, as `Applications  type to search`, and stays in view at the bottom however many Windows there are.
- Application rows look and match as in Launch Mode. Workspace rows look and match as in Workspace Mode; Window rows look and match as in Window Mode.
- With an empty query, the Selection is the Previous Window (the 2nd entry under "Windows"), so `Super+Space, Enter` flips back like Alt-Tab. Once you type, the Selection is the first match.
- `Enter` acts on the Selection. `Shift+Enter` creates a new Workspace named after the query, as in Workspace Mode.

### Window Mode

- Ordered by Window History (most recently focused first).
- Each row shows the Window title, the app (WM_CLASS) and the Workspace name. Filtering matches all three.
- Includes Windows on every Workspace, minimized Windows (un-minimized when chosen) and sticky Windows (focused without changing Workspace).
- Excludes docks, panels, the desktop and skip-taskbar Windows.
- Choosing a Window switches to its Workspace first, then activates it.

### Launch Mode

- Lists installed Applications: those in Application History first (most recently Launched first), then the rest by name.
- Each row shows the Application's name, then its generic name or, failing that, its desktop file ID. Filtering matches the name, generic name and keywords. A match at the start of the name ranks first, and a name ranks above as good a match in the other two.
- The Selection starts at the first entry, so `hotkey, Enter` Launches the last Application again.
- `Enter` (or `Shift+Enter`) always starts a new instance, on the current Workspace, with `gio launch`.
- Applications are read from `.desktop` files when the daemon starts, and again half a second after their folders stop changing (but never while a Mode is open). `Ctrl+R` covers what that misses: an `applications` folder that didn't exist at the last read, or a `TryExec` program installed later.

### All Modes

- When Workspace or Window Mode opens, the Selection is the 2nd entry, so `hotkey, Enter` flips to the most recent other entry.
- Matching is fzf-style fuzzy subsequence matching with bonuses for word starts and consecutive characters. Exact prefix matches rank first.
- The list is a snapshot taken when the Mode opens and doesn't update while it's open, except that `Ctrl+R` refreshes it, rereads the Applications and keeps the query. A chosen Window that has since closed is ignored quietly.
- `→` or `Super` rotates to the next Mode, in the order Jump, Workspace, Window, Launch and back to Jump. `←` or `Shift+Super` rotates backwards. `Backspace` with an empty query goes back to Jump Mode. The query is kept, and otherwise the new Mode is as if it had just been opened.
- `Super` rotates when pressed, not when released, so letting go of the opening hotkey does nothing. A space typed while `Super` is held is ignored, so pressing `Super+Space` again only rotates.
- Text is drawn in the system's `sans-serif` font. A character that font lacks is drawn in another installed font that has it, or as a box if none does. Rows keep their height whatever the font.
- The Mode appears centred on the monitor of the active Window, falling back to the pointer's monitor.
- It closes on `Esc`, on focus loss and after any action.

## History

- **Workspace History** comes from watching `_NET_CURRENT_DESKTOP`, so it covers every switch, including ones made with xfwm4 keys or the pager.
- On every `_NET_DESKTOP_NAMES` change, the history is rewritten:
  - A reordering of names is a **Workspace Swap**, and history entries follow their Workspaces to their new positions.
  - A single changed name is a **Workspace Rename** and keeps its index.
- Workspace History is **saved to disk** at `$XDG_STATE_HOME/xfjmp/workspace-history` (default `~/.local/state/xfjmp/workspace-history`):
  - One line per entry, `index<TAB>name`, most recent first.
  - Written on every Workspace change by writing a temp file and renaming it over the old one.
- On load, each saved entry is reconciled:
  1. If the name still exists, use its current index. Duplicate names take the one nearest the saved index.
  2. Otherwise, if the saved index still exists, keep it (treated as a rename).
  3. Otherwise, drop the entry.
- **Application History** records each Application Launched from xfjmp (the last 100). It is saved the same way as `application-history`, one desktop file ID per line.
- **Window History** comes from watching `_NET_ACTIVE_WINDOW` and is kept in memory only.

## Engineering

- Pin the latest stable Zig release in `build.zig.zon` (`minimum_zig_version`). Install it from the official tarball.
- Link the system libX11, libXft, libXrandr and fontconfig dynamically.
- Ship as ReleaseSafe. Safety checks are off only in the matcher's inner loop, which is fuzzed in Debug instead.
- The core contains no X code. It is unit-tested with `zig build test` and fuzzed with `zig build fuzz`. It covers:
  - matching and ranking
  - Workspace History, including the swap/rename rewrite, persistence and reconciliation on load
  - Window History
  - Application History
  - parsing `.desktop` files
- What the Modes list and select is kept apart from X too, in `src/mode.zig`, with its own unit tests.
- Everything that knows about X is in `src/x11/`, a thin shell around the rest. `zig build integration` tests it by driving a real daemon in a private X session, and `zig build valgrind` runs the same tests under Valgrind.
- Speed is the main goal and low memory use the second. Where they conflict, speed wins.
- The [performance suite](perf/README.md) compares two commits and fails if a hot path gets slower or the daemon uses more memory. An integration test checks that the daemon doesn't grow with use.
