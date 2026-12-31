# Moving a window from another program

AI-assisted text by GPT-6. The harness did not expose reasoning effort.

Updated in OMFP thread: 01MB2DA32PHFEBMEXEXR9ZT6ZJ

Suppose two terminals share a process and only one should go to `o8`.
Read their window IDs, move the chosen window, then switch to `o8` if you
want to follow it. The commands never send keyboard shortcuts.

## Enable control for this user

Control is off by default. In Home Manager, set
`services.mcmonad.workspaceControl = true;` and activate the configuration.
That installs `mcmonadctl` and starts the brain with
`MCMONAD_WORKSPACE_CONTROL=1`. For a manual build, `nix build .#mcmonad`
provides both binaries. Set that variable in the brain's environment at
launch. The paired apps speak protocol 22. The control client and its
JSON replies still use version 1.

**Every local process that can connect as your macOS user can use these
commands.** That includes background agents. McMonad checks the socket
user. It grants no separate permissions per application. Turn the option
off and restart McMonad to revoke access.

## Let an agent use the client

The [McMonad skill](../skills/mcmonadctl/SKILL.md) teaches an agent with
local command access how to identify one window and verify a move. Copy
the `skills/mcmonadctl` directory into your agent's skills directory and
start a fresh session. The skill uses the same client and permissions as
your terminal. It does not enable control.

Try “Which workspace holds the focused window?” first. Then try “Move
the focused window to o8 and leave me here” with a tag from your setup.

## Pick a window and verify its location

```console
mcmonadctl status --guarded
mcmonadctl shift 11 101 1 o8 --if-current REVISION
mcmonadctl status --guarded
mcmonadctl view o8 --if-current NEW_REVISION
```

Use the top-level `revision` from the first read in place of `REVISION`.
The shift leaves the current workspace in view. Only run the last two
commands if you want to follow the window. Use the next read's revision
for the view after confirming the same window is still at the destination.

`status` returns a JSON object with `state.current`, `state.focused` and
`state.workspaces`. Each workspace has a `tag`, a `screen` number or
`null` if hidden, and `windows` containing `windowId` and `pid` pairs.
An empty workspace is valid. The API omits titles, command lines,
screenshots and browser information.

In the example, window 11 belongs to process 101 and must still be on
workspace `1`. Use the actual numbers and tag from the current status.
McMonad refuses a missing or stale selection, an unknown destination or
a sticky window that would follow its display. It never substitutes the
focused window. IDs can be reused, so do not save a selection across
sessions. `view` follows your usual screen affinity and focus settings.

Successful changes return the resulting state after the brain checks
the destination. This confirms McMonad's placement decision. It cannot
guarantee that a native fullscreen window has left its macOS Space or
that an app accepted every resize.

A cross-workspace change briefly shows a Links card such as
`codex (w) -> o8`. The core gets the executable and ancestors from the
socket peer. The brain looks for their nearest managed window **before**
the change, preferring focus and visible windows when a process has
several. If no ancestor has a window, the card says `codex -> o8`.
The source is an attribution heuristic. The expected source argument
to `shift` refers only to the window being moved. Reads, rejected calls
and unchanged placements stay quiet.

## Why check the revision?

Suppose a move succeeds but its reply never arrives. Someone sends the
window back before the agent reads status. The window ID, PID and source
can now all match the original selection. A second unguarded move would
undo the other person's decision.

`status --guarded` returns the same revision to readers until a layout
pass or an attempted control change retires it. Even a harmless layout
pass can do this. The brain checks the revision on its event loop before
changing anything. A stale command returns `StaleRevision` with no
placement notice. Read again and reconsider the user's intent. Never
attach a new revision to an old request automatically.

The revision is a freshness check. It grants no authority, carries no
history and expires across restarts. Ordinary `status`, `view` and
`shift` remain available to existing callers. An unguarded shift checks
the current source only. If a component rejects the guarded syntax,
update the pair before relying on revision checks.

## Local API v1

Connect to `~/.config/mcmonad/query.sock` as the logged-in user. Send one
UTF-8 JSON array of strings and a newline, at most 4096 bytes before the
newline. Read one JSON line, then close. Each array below is a separate
connection.

```json
["v1","status"]
["v1","shift","11","101","1","o8"]
["v1","view","o8"]
["v1","status","--guarded"]
["v1","shift","11","101","1","o8","--if-current","0ff5f752-9ae9-4a71-ab09-253db798aa77"]
["v1","view","o8","--if-current","8eea0904-1a70-488d-af2e-81baea974deb"]
```

Both IDs are positive decimal strings. The CLI accepts the same arguments
after `v1`. Unknown versions and extra arguments have no effect. Existing
screen queries and link requests retain their object formats.

Replies carry `version: 1` and `ok`. A success contains `state`. A
rejection contains `error` and `message`. The CLI exits nonzero on any
failure. `StaleWindow` requires a fresh selection. The brain refuses a
request more than two seconds old. Up to four calls may await answers at
once. The core waits three seconds and the client waits five. A timeout,
`Unconfirmed`, a broken connection or a malformed reply leaves the result
unknown. Read fresh status to check the current placement. The result
cannot establish what happened in between.

After rollback, an older core can close the connection without a reply.
Use the matching client and binaries. Control adds no fields to the
saved workspace state.
