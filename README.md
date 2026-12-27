# xfjmp

A small, very fast, keyboard-driven Window & Workspace switcher and application launcher, for Xfce and other X11 desktops.

Speed is the main engineering goal: a resident daemon keeps everything it needs in memory, and a [performance suite](perf/README.md) checks the hot paths for regressions. Low memory use comes second, and the suite checks that too.

![Jump Mode with the query "mu", listing matching Workspaces, Windows and Applications](docs/screenshot.png)

- Jump Mode (the default): fuzzy-find Workspaces, Windows and Applications in one list, under separate headings. The list shows Applications once you type.
- Window Mode: fuzzy-find any Window on any Workspace and jump to it.
- Workspace Mode: fuzzy-find a Workspace by name and switch to it. `Shift+Enter` creates a new one named after your query.
- Launch Mode: fuzzy-find an installed Application and start it.
- Toggle: go straight back to the Previous Workspace, with no UI.

[plan.md](plan.md) describes the full behaviour. [GLOSSARY.md](GLOSSARY.md) defines the terms. [docs/adr/](docs/adr/) records the design decisions.

## Build

You need Zig 0.17.1 and the development headers for X11, Xft, Xrandr and fontconfig (`libx11-dev libxft-dev libxrandr-dev libfontconfig-dev` on Debian/Ubuntu).

```sh
zig build test                                       # unit tests
zig build fuzz --fuzz=200K                           # fuzz the parser, histories and matcher (~2 minutes)
zig build integration                                # drive a real daemon in a private X session (~1 minute)
zig build valgrind                                   # the same under Valgrind (~3 minutes)
zig build -Doptimize=ReleaseSafe --prefix ~/.local  # installs ~/.local/bin/xfjmp
```

Both `integration` and `valgrind` need Python 3 and these packages: `xvfb xfwm4 xfce4-settings xfconf xterm xdotool wmctrl dbus imagemagick x11-utils x11-xserver-utils libglib2.0-bin`. The `valgrind` step also needs the `valgrind` package. To run only some of the tests, name them: `zig build integration -- --only redraw`.

## Set up

1. Start the daemon at login:

   ```sh
   cp ~/.local/share/xfjmp/xfjmp.desktop ~/.config/autostart/
   ```

   If the daemon isn't running, the first hotkey press starts it.

2. Add keyboard shortcuts. In Xfce, they are in **Settings → Keyboard → Application Shortcuts**:

   | Hotkey              | Command            |
   | ------------------- | ------------------ |
   | `Super+Space`       | `xfjmp jump`       |
   | `Super+Shift+Space` | `xfjmp workspaces` |
   | `Super+grave`       | `xfjmp toggle`     |

   Window Mode (`xfjmp windows`) and Launch Mode (`xfjmp launch`) have no default hotkey. If you want one, bind it here.

## Other desktops

xfjmp is made for Xfce, but it needs only X11 and a window manager that follows [EWMH](https://specifications.freedesktop.org/wm-spec/latest/). On other desktops, set the hotkeys with whatever tool the desktop has, or with `sxhkd`.

- In a manual test, everything worked in Openbox, Metacity, Marco (MATE) and IceWM: listing, switching, toggling and creating Workspaces.
- i3 does not let other programs add Workspaces, so `Shift+Enter` does nothing there.
- xfjmp does not work on Wayland.

## Keys in a Mode

| Key                                | Action                                  |
| ---------------------------------- | --------------------------------------- |
| type                               | filter (space-separated terms)          |
| `Enter`                            | switch to the Selection                 |
| `Shift+Enter`                      | Jump/Workspace Mode: create Workspace   |
| `Tab` / `↓` / `Ctrl+N` / `Ctrl+J`  | move Selection down                     |
| `Shift+Tab` / `↑` / `Ctrl+P` / `Ctrl+K` | move Selection up                  |
| `Page Down` / `Page Up`            | move Selection by a page                |
| `→` / `Super`                      | next Mode, keeping the query            |
| `←` / `Shift+Super`                | previous Mode, keeping the query        |
| `Backspace` with an empty query    | back to Jump Mode                       |
| `Backspace`, `Ctrl+W`, `Ctrl+U`    | delete char, word, line                 |
| `Ctrl+R`                           | refresh, rereading installed Applications |
| `Esc`, `Ctrl+G`, click outside     | close                                   |

The daemon saves Workspace History and Application History in `$XDG_STATE_HOME/xfjmp/` (default `~/.local/state/xfjmp/`). It reads the installed Applications when it starts and when they change. It starts them with `gio launch`.

## License

xfjmp is free software, licensed under the [GNU General Public License v3.0](LICENSE).
