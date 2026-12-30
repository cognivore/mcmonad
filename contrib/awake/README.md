# awake

*AI-assisted update to the build instructions by GPT-6. Reasoning effort unavailable.*

*AI-generated text: model claude-opus-5-5; reasoning effort unavailable (not exposed by the harness).*

Close the lid, put the Mac in a bag, and everything keeps running, locked and
dark, until a time limit, a battery floor or the heat ends it. Then the Mac
goes to sleep.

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
awake stop            # end the running session; the Mac is not put to sleep
```

A session locks the screen with macOS's own Lock Screen (a password is
needed at once, whatever the screen-saver delay) and turns every display
off: the built-in one and any you have attached, Sidecar included.
A session whose lock does not take within five seconds does not start.
While it runs, every five seconds:

- time up, battery at the floor (on battery), or the Mac running hot
  (thermal pressure serious or worse) ends it and puts the Mac to sleep;
- with the lid closed, the screen is locked again if it came unlocked, and
  the displays are turned off again if any one of them came back on;
- with the lid open, nothing is forced: you are at the Mac.

Ctrl-C, `awake stop`, *Stop* in the menu, or mcmonad going away ends it
early: normal sleep comes back and the Mac is not put to sleep (unless the
lid is closed, below).

## How it is built

| Part | What it does |
| --- | --- |
| `core/` | Every decision, in pure Rust (`no_std`), with tests |
| `native/` | `awake`, which runs a session in the foreground, and `awake-guard`; they read the Mac (`pmset`, `ioreg`, CoreGraphics, the thermal-pressure notification) and carry out the core's answers |

Only root can disable sleep, so the guard does it, and it follows one rule:
sleep is disabled exactly while a live `awake` (the one beside the guard)
holds an unexpired lease (`/Users/Shared/de.memorici.awake/lease`). If the
session ends, crashes or is killed, the guard restores normal sleep within
two seconds, and puts the Mac to sleep if the lid is closed. It never undoes
a setting it did not make. mcmonad-core registers the guard with
SMAppService; until you allow MCMonadCore under *System Settings → General →
Login Items & Extensions*, a session ends after fifteen seconds and says why.
The guard's log is `/var/log/mcmonad-awake-guard.log`; sessions log to
`~/Library/Logs/awake.log`.

`awake --json` prints one line per change for mcmonad (protocol 1,
`awake_core::Report`) and also ends when its stdin closes, so a session
never outlives the mcmonad-core that started it. `awake check <length>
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
