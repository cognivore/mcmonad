---
name: mcmonadctl
description: Inspect McMonad workspaces on macOS, move a specific window to another workspace, or switch views with mcmonadctl. Use for requests like “send this Ghostty window to o8 and leave me here”.
---

# McMonad workspace control

Run `mcmonadctl status` as the logged-in user on the Mac. This is the only
command needed for inspection. If the command is off PATH, the desktop app
also carries it at `MCMonad.app/Contents/MacOS/mcmonadctl` under
`~/Applications` or `/Applications`. If control is disabled, explain that
the user must opt in. Leave permissions and configuration alone.

## Identify the window

Use a fresh successful v1 reply. `state.current` is the active tag and
`state.focused` is a window reference or null. Each entry in
`state.workspaces` has a `tag`, a `screen` (null when hidden) and `windows`
with `windowId` and `pid`. Tags are strings. Check the requested destination
exists, including when empty.

For a focused-window request, match both fields of `focused` to its workspace.
If focus is null, report that no managed window has focus.
For a named app, match all its local PIDs against the windows, for example
using `pgrep -ix Ghostty`. One app can run several processes and several
windows can share a PID. Status omits titles. Narrow candidates by the
user's requested workspace or window. If ambiguity remains, ask which
window they mean. Never guess from list order or substitute the focused
window. Keep unrelated window details private.

## Change only what the user requested

- To move one window, run `mcmonadctl shift WINDOW_ID PID FROM TO` with the
  selected pair, its observed source tag and the requested destination.
  Pass each tag as one literal argument. A shift leaves the current workspace
  in view. Skip it if the window is already there.
- To switch workspaces, run `mcmonadctl view TAG` only when asked to switch
  or follow. If following a move, confirm the move first.

Check the exit status and the returned state. A successful shift puts the
same pair under the destination tag. A successful view sets `current`.
This confirms McMonad's assignment. Claims about the visible frame or a
native macOS Space require a separate observation.

On `StaleWindow`, discard the selection and identify the target again.
A timeout, lost reply or `Unconfirmed` can follow an applied change. Read
status before deciding what remains to do. Never replay a move blindly or
substitute a focus-based shortcut. Stop if the intended window is uncertain.
