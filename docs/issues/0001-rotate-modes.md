# Rotate between Modes with ←/→ or Super

Status: done

Jump Mode searches Workspaces, Windows and Applications together. Add a fast way to switch to another Mode while one is open, without losing the query.

## Keys

| Key | Action |
| --- | --- |
| `→` or `Super` | next Mode: Jump → Workspace → Window → Launch → Jump |
| `←` or `Shift+Super` | the same, backwards |
| `Backspace` with an empty query | back to Jump Mode |

So with the default hotkey, you press `Super+Space` to open Jump Mode, then tap `Super` to rotate.

## Behaviour

- The keys work in every Mode, however it was opened.
- Rotating keeps the query. Otherwise the new Mode is just as if it had been opened directly: same prompt, list, starting Selection and `Shift+Enter`.
- A Mode with no matches is still shown, not skipped.
- `xfjmp jump` still opens Jump Mode every time, so `Super+Space, Enter` still goes to the Previous Window.

## The Super key

- Act on the key **press**, not the release. The release of `Super` left over from the opening hotkey then does nothing, and there is no need to track releases.
- While `Super` is held, a space does not type into the query. Otherwise pressing `Super+Space` again would rotate and also add a space. Other keys still type, so a letter pressed just before `Super` is released isn't lost.
- Handle both `Super_L` and `Super_R`.
- To check by hand: some setups open a menu when `Super` is tapped alone, through an Xfce shortcut or a tool such as `xcape`. The daemon grabs the keyboard while a Mode is open, which should stop ordinary shortcuts, but `xcape` works differently and may still open the menu.

## Implementation notes

- `reload` in `src/daemon.zig` already swaps in a fresh Mode and keeps the query. Rotating can share that, with a different `kind` and without the rescan.
- The popup should stay up while rotating, keeping its keyboard grab, rather than closing and opening again.
- A fresh snapshot asks the X server for the Windows again. Measured with 40 Windows, rotating takes about 4.6 ms, the same as opening a Mode, so there is no need to reuse the list from the Mode being left.

## Done when

- [x] The keys and behaviour above work.
- [x] `test/integration.py` covers rotating both ways by arrow and by `Super`, keeping the query, `Backspace`, and `Super+Space` while open.
- [x] `perf/e2e.py` times rotating, and `perf/compare.py` flags no regression.
- [x] `plan.md` and the README's key table are updated.

## Not included

- Direct keys for each Mode, such as `Alt+1`.
- Home-row aliases such as `Ctrl+H` / `Ctrl+L`.
