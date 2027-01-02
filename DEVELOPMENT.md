# Developing McMonad

*AI-assisted update by GPT-6. Reasoning effort unavailable.*

Start with the change you want a keypress to make. For example,
Option-Shift-2 calls `windows (W.shift "2")`. The kernel checks that
edit against a snapshot and asks a layout for the tiled windows on each
screen. The Haskell runtime sends the resulting frame, parking and focus
commands. Swift checks the current native owner before acting.

## Where a change belongs

| Area | Source | Responsibility |
|---|---|---|
| Pure transitions | [kernel](kernel/src/MCMonad/Kernel.hs) | `XMonad.StackSet`, workspace ownership, screen placement, focus guards and frame plans |
| Runtime | [runtime](runtime/src/MCMonad/Runtime.hs) | Startup, the event loop, user hooks, persistence, protocol and effects |
| Native server | [core](core/Package.swift) | Swift 6, Accessibility, SkyLight, input, IPC and display operations |
| Desktop | [Haskell entry point](haskell/src/MCMonad/Main.hs) and [Swift entry point](core/Sources/MCDesktop) | Compose optional features and keep the `import MCMonad` API |
| Features | [contrib](contrib) | Small libraries with individual READMEs and source inputs |
| Distribution | [nix](nix), [scripts](scripts) | Compiler closure, signing, bundle relocation, installation, supervision and verification |

`mcmonad-kernel` depends on base, containers, time and xmonad. A
`Transition` owns the checked desktop from which projection runs. A
layout can assign a subset of its tiles. Missing tiles park. Foreign,
duplicate or invalid assignments reject that screen's answer and fall
back to the focused tile. Native floats retain their application geometry.

Both profiles run `mcmonad-runtime`. The minimal executable passes
`noExtensions`. Desktop callbacks publish overlays and timers, route links
and handle optional control. Shared config and wire types still describe
desktop features for compatibility. Their implementations live outside
the kernel. `nix/swift.nix` builds the minimal server with no `Contrib`
directory. SwiftPM uses `core/Contrib` as a link to the same local sources.

## Local checks

Use Nix with flakes. Apple Silicon builds also need Apple's command line
tools. Nix supplies GHC, xmonad and Rust. The Swift build uses the host
SDK and toolchain. Run these commands from the checkout.

```console
nix flake check -L
nix develop -c cabal test --offline --project-dir=haskell all --keep-going --ghc-options=-Werror --test-show-details=direct
nix build .#mcmonad-app-minimal --out-link result-minimal
nix build .#mcmonad-app --out-link result-desktop
nix run .#verify-bundle -- --minimal result-minimal/Applications
nix run .#verify-bundle -- result-desktop/Applications
```

For a smaller edit, run `nix build .#mcmonad-kernel` or
`nix build .#mcmonad-runtime`. The flake checks also build the Haskell
desktop and, on Darwin, both Swift servers and awake. The
[macOS workflow](.github/workflows/macos.yml) shows the separate
supervisor, installation and rollback tests. Its installer test needs
both built pairs and explicitly includes the slow test. The
[release guide](docs/release.md) covers Installer packages, signing
and the difference between a local proof and a distributable build.

The kernel's finite model compares complete edits on a bounded
two-window desktop and checks layout answers on two displays. QuickCheck
generates larger StackSets. The runtime tests use isolated homes and
private sockets. They cover startup limits, fragmented reads, shutdown,
recovery, focus and real command ordering. None of these checks makes
a macOS app accept a requested frame or guarantees that arbitrary Haskell
code terminates. Native full screen, app size constraints and delayed
window observations need live tests.

## Test in a disposable macOS VM

On an Apple Silicon Mac, install Tart, Understudy, `rust-script` and
`timeout`. Prepare Understudy's English Tahoe `understudy-base` guest and
build the two pairs above. Run one clone at a time. Use `--force` so changes
in modules imported by `smoke.rs` reach the guest test on every run.

```console
nix develop -c rust-script --force tests/tart/smoke.rs result-minimal/Applications --minimal
nix develop -c rust-script --force tests/tart/smoke.rs result-desktop/Applications --compatibility
```

Grant Accessibility to MCMonadCore in the **guest** when prompted. The
test checks denial first. It exercises tiling, focus, parking and both
process restarts. Minimal also checks login job recovery and the absence
of additional permission prompts. Desktop exercises a native fullscreen
Space, same-process documents, a settings panel, Calculator, local
workspace control and both failed and successful config edits.
The harness stops and removes its named clone. For an unattended test,
`--guest-password-stdin` accepts the disposable fixture's password on
a pipe. Keep personal credentials out of the harness.

### Test an upgrade

Use two builds of the same profile, with different signed core executables
and a shared signing identity. Only the old build receives Accessibility.
Pass the replacement app directory for Finder, or a trusted flat package
for macOS Installer. The package runs inside the disposable guest.

```console
nix develop -c rust-script --force tests/tart/smoke.rs new/Applications --minimal --upgrade-from old/Applications
nix develop -c rust-script --force tests/tart/smoke.rs desktop.pkg --upgrade-from previous/Applications --ghostty
```

The second command copies the host's `/Applications/Ghostty.app` into
the clone, presses Option-Shift-Return and checks the new terminal's
actual frame, focus and parking. Omit `--ghostty` to use only built-in
Mac applications. Both commands verify that launchd, the Swift core and
the Haskell program have moved to the installed files.

To test the Home Manager activation helper, use two signed desktop
pairs with build identifiers. Build the helper from this checkout.

```console
nix develop -c rustc --edition=2021 -Dwarnings -O scripts/install/main.rs -o result-activation
nix develop -c rust-script --force tests/tart/smoke.rs new/Applications --upgrade-from old/Applications --home-manager ./result-activation
```

The guest installs under `~/Applications`. It rejects a bad configuration
and checks that all three processes still map the old executables. It then
restores the bundled configuration, upgrades, and activates again. Only
the upgrade should start new processes. This tests the helper and live
handoff in a clean guest. It leaves the host’s configuration, signing keys
and Home Manager generation alone.

## Vendored and upstream inputs

Edit `contrib/<feature>` here. [The root flake](flake.nix) uses those
paths. [The upstream flake](upstream/flake.nix) selects the matching
public repositories and pins their revisions in `upstream/flake.lock`.
Both use the same package definitions. For example, a local checkout of
a feature can replace one input.

```console
nix build .#mcmonad-core --override-input launcher path:../mcmonad-contrib-launcher
nix build ./upstream#mcmonad-app
nix build ./upstream#mcmonad-app-minimal
```

The public repositories are source inputs, with awake also usable as
a standalone flake. Haskell libraries under `haskell/` inside a feature
use the host compiler and runtime. Swift targets under `swift/` use the
host package manifest. To publish a feature, split only its subtree,
fast-forward its public `main`, then update the corresponding upstream
pin. Never publish the parent history to a feature repository.

```console
git subtree split --prefix=contrib/launcher
nix flake update --flake ./upstream launcher
```

When sources agree, the root and upstream versions of each app should
produce the same store path on the same system. In a downstream Cabal
project use `(mcmonad.lib.haskellFor hself).mcmonad` inside its Haskell
package override. This supplies the split dependencies with the caller's
GHC. A path to `haskell/` alone omits the runtime, kernel and features.

## Compatibility boundaries

- The private socket is `~/.config/mcmonad/core.sock`. Both sides check
  the peer user. Use one `newEventReader conn` per session and pass it to
  `readEvent`, `readEventBefore` and `drainReadyEvents` so partial frames
  have a single owner.
- The paired apps use protocol **22**. The daemon sends
  `{"event":"ready","protocolVersion":22}` before the brain issues
  commands. A custom program must report the same version.
  `HideWindows` and `ShowWindows` take `[WindowRef]`, encoded as
  `windows` with a window ID and PID. Focus queries and both forms of
  reply require a positive 64-bit `id`. Use `queryFocusedWindow` in
  configs so rollback, duplicates and empty answers are handled for you.
- The optional [local control API](docs/workspace-control.md) has its
  own version and socket. Enabling it grants same-user processes the
  ability to inspect and change workspaces.
- State readers accept versions 3 and 4. Keep the version 4 `Show`/`Read`
  record stable. Add optional durable fields to the JSON extras file.
  Unreadable or incompatible snapshots need a recovery copy before
  replacement. A saved `(windowId, pid)` can survive a process restart.
  It does not identify a window across a reboot or login.
