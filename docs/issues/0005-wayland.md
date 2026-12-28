# Work on Wayland

Status: open. Low priority. Wait until Xfce's Wayland compositor, xfwl4, is ready for daily use.

xfjmp needs an X server. In a Wayland session it could at best run through XWayland, where it would only see Windows that also use XWayland.

## What is ready

Everything that knows about X is in `src/x11/`. The rest gets plain events (`src/event.zig`) and calls a few functions:

| File | What a Wayland version would replace |
| --- | --- |
| `x11/desktop.zig` | listing Workspaces and Windows, switching, creating a Workspace |
| `x11/popup.zig`, `x11/fonts.zig` | the popup's window, its keys, and drawing rectangles and text |
| `x11/events.zig` | turning X events into the daemon's |

There is deliberately no general interface for a "backend". With only X to design against, it would be a guess. Make one when the second version exists.

## What Wayland changes

Checked in December 2026. These protocols are young, so check again.

- **Windows.** There is no single standard.
  - [wlr-foreign-toplevel-management](https://wayland.app/protocols/wlr-foreign-toplevel-management-unstable-v1) lists and activates Windows, but doesn't say which Workspace they are on. Window Mode and the app list in Workspace Mode show that.
  - [ext-foreign-toplevel-list](https://wayland.app/protocols/ext-foreign-toplevel-list-v1) only lists them.
  - KDE [declined the first](https://bugs.kde.org/show_bug.cgi?id=502647) and has its own.
  - Windows have no numbers as in X, so the Wayland code must hand out each `WindowId`.
- **Workspaces.** [ext-workspace](https://wayland.app/protocols/ext-workspace-v1) lists them, switches to them, and creates one by name. A compositor may ignore the last, and says whether it offers it. It has no way to reorder or rename them.
- **State is pushed, not asked for.** X answers questions when a Mode opens. Wayland sends changes as they happen, so the Wayland code must keep its own lists of Windows and Workspaces.
- **The popup.** It would use [wlr-layer-shell](https://wayland.app/protocols/wlr-layer-shell-unstable-v1) and ask for exclusive keyboard focus. [Most compositors except GNOME](https://github.com/JetBrains/compose-multiplatform/issues/4518) are said to have it. There are no grabs, so noticing a click elsewhere needs another way.
- **Text.** Xft only works with X. Wayland needs its own drawing into shared memory, with FreeType and fontconfig, or a library such as Pango. This is probably the largest part, and overlaps with [0004](0004-right-to-left-text.md).
- **Hotkeys** are set in the compositor, and run the same client as now.

## Xfce

xfwl4 had its [first preview release](https://blog.xfce.org/2026/06/) in June 2026. [Its source](https://gitlab.xfce.org/xfce/xfwl4) has both protocols for Windows above, and one of Xfce's own that may say more. Whether it has ext-workspace wasn't confirmed.

## Questions to settle first

- Does xfwl4 say which Workspace a Window is on?
- One binary that picks X or Wayland as it starts, or one build for each? A single binary is easier to install, but loading both sets of libraries costs memory. Measure it.
- How to test it? The integration tests and the perf suite drive Xvfb with xdotool and wmctrl. They would need a compositor without a screen, and something to press keys in it.

## Done when

- [ ] A spike in `docs/spikes/` answers the questions above, using xfwl4.
- [ ] Every Mode and Toggle work in an xfwl4 session. Anything it can't do is in `plan.md`.
- [ ] Integration tests cover the Wayland version.
- [ ] `perf/compare.py` flags no regression on X.
- [ ] An ADR records how X and Wayland versions share code, and which other compositors are supported.
