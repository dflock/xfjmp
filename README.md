# xfjmp

A small, fast, keyboard-driven Workspace and Window switcher, and application launcher, for Xfce (X11).

- **Jump Mode** (the default): fuzzy-find Workspaces, Windows and Applications in one list, under separate headings. Applications are listed once you type.
- **Window Mode**: fuzzy-find any Window on any Workspace and jump to it.
- **Workspace Mode**: fuzzy-find a Workspace by name and switch to it; `Shift+Enter` creates a new one named after your query.
- **Launch Mode**: fuzzy-find an installed Application and start it.
- **Toggle**: flip straight back to the Previous Workspace, with no UI.

See [plan.md](plan.md) for the full behaviour, [GLOSSARY.md](GLOSSARY.md) for terms and [docs/adr/](docs/adr/) for design decisions.

## Build

Needs Zig 0.17.1 and the X11, Xft, Xrandr and fontconfig development headers (`libx11-dev libxft-dev libxrandr-dev libfontconfig-dev` on Debian/Ubuntu).

```sh
zig build test                                       # unit tests
zig build fuzz --fuzz=200K                           # fuzz the parser, histories and matcher (~2 minutes)
zig build integration                                # drive a real daemon in a private X session (~1 minute)
zig build valgrind                                   # the same under Valgrind (~3 minutes)
zig build -Doptimize=ReleaseSafe --prefix ~/.local  # installs ~/.local/bin/xfjmp
```

`integration` and `valgrind` need `xvfb xfwm4 xfce4-settings xfconf xterm xdotool wmctrl dbus imagemagick x11-xserver-utils libglib2.0-bin`, Python 3 and, for the last, `valgrind`. To run only some of them: `zig build integration -- --only redraw`.

## Set up

1. Start the daemon at login:

   ```sh
   cp ~/.local/share/xfjmp/xfjmp.desktop ~/.config/autostart/
   ```

   If the daemon isn't running, the first hotkey press starts it.

2. Add keyboard shortcuts in **Settings → Keyboard → Application Shortcuts**:

   | Hotkey              | Command            |
   | ------------------- | ------------------ |
   | `Super+Space`       | `xfjmp jump`       |
   | `Super+Shift+Space` | `xfjmp workspaces` |
   | `Super+grave`       | `xfjmp toggle`     |

   Window Mode (`xfjmp windows`) and Launch Mode (`xfjmp launch`) have no default hotkey; bind one if you want it.

## Keys in a Mode

| Key                                | Action                                  |
| ---------------------------------- | --------------------------------------- |
| type                               | filter (space-separated terms)          |
| `Enter`                            | switch to the Selection                 |
| `Shift+Enter`                      | Jump/Workspace Mode: create Workspace   |
| `Tab` / `↓` / `Ctrl+N` / `Ctrl+J`  | move Selection down                     |
| `Shift+Tab` / `↑` / `Ctrl+P` / `Ctrl+K` | move Selection up                  |
| `Page Down` / `Page Up`            | move Selection by a page                |
| `Backspace`, `Ctrl+W`, `Ctrl+U`    | delete char, word, line                 |
| `Ctrl+R`                           | refresh, rereading installed Applications |
| `Esc`, `Ctrl+G`, click outside     | close                                   |

Workspace History and Application History are saved in `$XDG_STATE_HOME/xfjmp/` (default `~/.local/state/xfjmp/`). Installed Applications are read when the daemon starts and when they change, and started with `gio launch`.

## License

xfjmp is free software, licensed under the [GNU General Public License v3.0](LICENSE).
