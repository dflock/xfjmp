# xfjmp

A fast keyboard-driven switcher for Xfce that moves you between Workspaces and Windows. It switches; it does not launch applications.

## Language

**Workspace**:
One of Xfce's named virtual screens, each holding its own set of Windows.
_Avoid_: Desktop, virtual desktop

**Window**:
A top-level application window that the user can switch to.
_Avoid_: Client, app

**Previous Workspace**:
The Workspace the user was on immediately before the current one.
_Avoid_: Last desktop, back

**Workspace History**:
The Workspaces the user has visited, ordered most-recently-visited first.
_Avoid_: MRU list, stack

**Window History**:
The Windows ordered by when they last had focus, most recent first.
_Avoid_: Focus stack, Alt-Tab order

**Workspace Swap**:
Moving two Workspaces' names and Windows between their positions. Each Workspace keeps its identity and its place in Workspace History.

**Workspace Rename**:
Changing a Workspace's name without changing its position or identity.

### Modes

**Workspace Mode**:
The launcher prompt that lists and filters Workspaces only.

**Window Mode**:
The launcher prompt that lists and filters Windows only.

**Jump Mode**:
The default launcher prompt, listing Workspaces and Windows together under separate "Workspaces" and "Windows" headings.
_Avoid_: Unified mode, combined mode

**Toggle**:
The headless action that switches straight to the Previous Workspace without showing any UI.
_Avoid_: Back, flip

**Selection**:
The highlighted entry in a Mode, which `Enter` acts on. When a Mode opens, the Selection is the second-most-recent entry.
