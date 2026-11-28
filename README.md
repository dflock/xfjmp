# xfjmp

A small, fast, keyboard-driven Workspace and Window switcher for Xfce (X11).

- **Jump Mode** (the default): fuzzy-find Workspaces and Windows in one list, under separate headings.
- **Window Mode**: fuzzy-find any Window on any Workspace and jump to it.
- **Workspace Mode**: fuzzy-find a Workspace by name and switch to it; `Shift+Enter` creates a new one named after your query.
- **Toggle**: flip straight back to the Previous Workspace, with no UI.

It switches; it doesn't launch applications. See [plan.md](plan.md) for the full behaviour, [GLOSSARY.md](GLOSSARY.md) for terms and [docs/adr/](docs/adr/) for design decisions.

## Build

Needs Zig 0.17.1 and the X11, Xft, Xrandr and fontconfig development headers (`libx11-dev libxft-dev libxrandr-dev libfontconfig-dev` on Debian/Ubuntu).

```sh
zig build test                                       # unit tests
zig build -Doptimize=ReleaseSmall --prefix ~/.local  # installs ~/.local/bin/xfjmp
```

## Set up

1. Start the daemon at login:

   ```sh
   cp ~/.local/share/xfjmp/xfjmp.desktop ~/.config/autostart/
   ```

   If the daemon isn't running, the first hotkey press starts it.

2. Add keyboard shortcuts in **Settings → Keyboard → Application Shortcuts**:

   | Hotkey              | Command                                        |
   | ------------------- | ---------------------------------------------- |
   | `Super+Space`       | `xfjmp jump --key Super+space`                 |
   | `Super+Shift+Space` | `xfjmp workspaces --key Super+Shift+space`     |
   | `Super+grave`       | `xfjmp toggle`                                 |

   Window Mode (`xfjmp windows`) has no default hotkey; bind one if you want it.

   `--key` tells xfjmp which combo opened the Mode, so pressing it again moves the Selection down, Alt-Tab style.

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
| `Esc`, `Ctrl+G`, click outside     | close                                   |

Workspace History is saved in `$XDG_STATE_HOME/xfjmp/workspace-history` (default `~/.local/state/xfjmp/`).

## License

xfjmp is free software, licensed under the [GNU General Public License v3.0](LICENSE).
