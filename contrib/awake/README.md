# awake

*AI-assisted update to the build instructions and sleep reporting by GPT-6. Reasoning effort unavailable.*

*AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).*

awake keeps the Mac running with its screen locked and displays dark.
When the timer expires, the battery runs low or the Mac gets hot, awake
asks macOS to sleep. Check the Mac before putting it away. Even when
awake reports "Sleep requested", macOS may still be awake.

awake ships inside mcmonad: both programs below are in
`MCMonadCore.app/Contents/Helpers`, the mcmonad menu has *Keep awake*, and
the guard's approval is one of mcmonad's permissions (see mcmonad's README).

## Using it

From mcmonad's launcher (`awake 2h`, then Return), its menu (*Keep awake ▸
30 minutes …*), or a terminal:

```sh
awake 60              # keep awake 60 minutes; ends early at 20% battery
awake 2h --floor 30   # two hours; end early at 30%
awake 1h30m           # minutes (90), hours (2h) or both; "1 hour 30 minutes" too
awake check 2h        # what it sees of the Mac and what a session would do
awake stop            # end the running session early
```

A session locks the screen with macOS's own Lock Screen (a password is
needed at once, whatever the screen-saver delay) and turns every display
off: the built-in one and any you have attached, Sidecar included.
A session whose lock does not take within five seconds does not start.
While it runs, every five seconds:

- time up, battery at the floor (on battery), or the Mac running hot
  (thermal pressure serious or worse) ends it and triggers a sleep request.
- with the lid closed, the screen is locked again if it came unlocked, and
  the displays are turned off again if any one of them came back on;
- with the lid open, nothing is forced: you are at the Mac.

Ctrl-C, `awake stop`, *Stop* in the menu or exiting mcmonad ends the
session early. The guard then tries to restore normal sleep and can
also request immediate sleep if the lid is closed.

## How it is built

| Part | What it does |
| --- | --- |
| `core/` | Every decision, in pure Rust (`no_std`), with tests |
| `native/` | `awake`, which runs a session in the foreground, and `awake-guard`; they read the Mac (`pmset`, `ioreg`, CoreGraphics, the thermal-pressure notification) and carry out the core's answers |

The guard runs as root. It reads a lease in
`/Users/Shared/de.memorici.awake/lease` from the copy of `awake` beside it.
It disables sleep while a live session requests it with a valid lease.
When the lease expires or the session exits, the guard checks its own
marker before undoing the setting. It waits two seconds between checks.
Removing a sleep request does not confirm that macOS has gone to sleep.

mcmonad-core registers the guard with SMAppService. Until you allow MCMonadCore under *System Settings → General →
Login Items & Extensions*, a session ends after fifteen seconds and says why.
The guard's log is `/var/log/mcmonad-awake-guard.log`; sessions log to
`~/Library/Logs/awake.log`.

`awake --json` prints one line per change for mcmonad (protocol 1,
`awake_core::Report`) and ends the session when it sees stdin close. `awake check <length>
--json` prints one report in phase `ready` (what a session would be),
`refused` or `failed`, which the launcher shows before Return; the length is
read by `awake_core::parse_minutes`, the only place that reads one.

## Building

Run `nix build` or `nix flake check` in this directory on macOS. Both
exercise the Rust workspace tests. The result contains `bin/awake` and
`bin/awake-guard`. McMonad installs the pair beside the guard's launchd
property list and registers the guard from the signed daemon bundle.

The McMonad checkout uses this directory as the `awake` flake input.
Run `nix build .#awake` at its root to build the same helpers. To test a
different checkout with the full desktop, run the following from McMonad.

```
nix build .#mcmonad-app --override-input awake path:/absolute/path/to/mcmonad-contrib-awake
```
