# Resident daemon with a socket client

xfjmp runs as a resident daemon that holds the X connection, keeps its window pre-created, and watches root-window property changes to maintain Workspace History and Window focus order. Xfce keyboard shortcuts run the same binary as a short-lived client (`xfjmp workspaces|windows|toggle`), which writes one command to a Unix socket in `$XDG_RUNTIME_DIR` and starts the daemon if it isn't running. We chose this because X keeps no record of Workspace history, so something has to observe every switch (including switches made with xfwm4 keys or the pager), and because a warm daemon can show its UI within a frame, where a cold exec takes roughly 20–50 ms.

## Considered Options

- **Pure one-shot exec**: simplest, but Toggle could only know about switches xfjmp itself made.
- **One-shot UI plus a separate history watcher**: two processes and still a cold start for the UI.
- **Daemon grabs its own hotkeys (`XGrabKey`)**: rejected because it conflicts with xfwm4 grabs and moves keybinding config out of Xfce.
