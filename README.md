# McMonad

## Have You Ever Wondered What Would Happen if XMonad Wore Clown Shoes

*v0.999999999999*

*AI-assisted update to the guide by GPT-6. Reasoning effort unavailable.*

McMonad tiles macOS windows with xmonad's `StackSet`. Option-J moves
focus. Option-Shift-2 sends a window to workspace 2. Option-2 takes you
there. The windows stay in their applications, on the same desktop Space.

## Choose a pair

Both builds use the same tiler and macOS window server. Pick one pair
for your login session.

| | Minimal | Desktop |
|---|---|---|
| Layouts at launch | Tall, Full | ThreeColMid, Tall, Full |
| Workspaces | 1–9 | Numbers, letters and keypad layers |
| Configuration | Fixed keys | Compiled Haskell, including xmonad-contrib adapters and `withSway` |
| Extras | None | Launcher, menu bar, timers, search, voice, links and optional local control |
| Saved placement | `minimal.state` | `mcmonad.state` |
| Nix package | `mcmonad-app-minimal` | `mcmonad-app` |

The desktop ships its compiler. Minimal needs neither a compiler nor
the desktop libraries. Both remember window positions across restarts.
Use the desktop build to keep an existing `mcmonad.hs`.

## Start on macOS

McMonad is tested on Apple Silicon with macOS Tahoe. Use one installation
method per login.

**Mac Installer.** For a versioned release with a signed `.pkg`, choose
the desktop or minimal package. Run it and open **McMonad** in Applications.
Allow **MCMonadCore** under System Settings → Privacy & Security →
Accessibility on first use. The package installs both apps together.
To update, run the new package. Open McMonad once when moving from an
older launcher. Later updates are detected automatically.

**Home Manager.** Import `mcmonad.homeManagerModules.default`, set
`services.mcmonad.enable = true;` and [choose a signing identity](docs/configuring.md#home-manager).
Update the flake input and switch normally. Home Manager owns both apps
in `~/Applications` and their login job.

**Building locally.** Use `nix build .#mcmonad-installer --out-link desktop.pkg`
or `nix build .#mcmonad-installer-minimal --out-link minimal.pkg`. These
local packages have unsigned wrappers. The app builds and development ZIPs
use ad-hoc signatures. Switching from one to a signed release, or changing
the ad-hoc build, can require a new Accessibility grant.

For a ZIP or the output of `nix build .#mcmonad-app` or
`nix build .#mcmonad-app-minimal`, copy **MCMonad.app** and **MCMonadCore.app**
from the same build into Applications and open **McMonad**. Nix puts the
two apps under `result/Applications`.

The [configuration guide](docs/configuring.md) covers both profiles,
changing the layout and restoring a previous setup.

## At the keyboard

Both profiles use Option. If another shortcut consumes Option-Space,
check Keyboard Shortcuts in System Settings and any key remapper.

| Keys | Action |
|---|---|
| Option-J / K | Focus the next / previous window |
| Option-Shift-J / K | Swap with the next / previous window |
| Option-Return | Swap with the master window |
| Option-H / L | Shrink / expand the master area |
| Option-Comma / Period | Add / remove a master slot |
| Option-Space | Cycle layouts |
| Option-1 … 9 | View a workspace |
| Option-Shift-1 … 9 | Send the focused window there |
| Option-W / E / R | Focus a display |
| Option-Shift-W / E / R | Send the window to a display |
| Option-Shift-C | Close the window macOS has focused, including ignored windows |
| Option-T | Return a floating window to tiling |
| Option-left-drag / right-drag | Move / resize a window and let it float |

On the desktop, **Option-P** opens the launcher, **Option-Shift-P**
searches windows and **Control-Option-P** asks an app for a new window
here. **Option-Shift-Return** opens Ghostty by default.
**Option-Command-Shift-J** follows the window macOS has focused.

## Go further

- [Configure your desktop](docs/configuring.md) covers compiled configs, display roles, restarts and recovery.
- [Troubleshoot Home Manager](TROUBLESHOOTING_WITH_NIX.md) explains startup, signatures and recovery.
- [Use the launcher](docs/launcher.md) covers timers, screenshots, OCR, voice, optional cloud requests and keeping a Mac awake.
- [Move a window from another program](docs/workspace-control.md) describes the opt-in `mcmonadctl` interface.
- [Build and test](DEVELOPMENT.md) maps the kernel, runtime, Swift targets, vendored libraries and public Nix inputs.
- [How McMonad started](docs/history/design.md) tells the original story behind the process boundary.

## Versioning

The versioning policy is to just keep adding 9s to the minor version after `0.` until we find a maintainer for this. Current version: `0.999999999999`. Next: `0.9999999999999`. Then `0.99999999999999`. This is called "ClownVer".

## Who made this and why?

McMonad was developed to enable performance among the engineering team at geoSurge. If you want to join our hip company, you are most welcome to. See https://geosurge.md110.se.
