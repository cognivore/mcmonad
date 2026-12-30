# Configuring McMonad

*AI-assisted update by GPT-6. Reasoning effort unavailable.*

The desktop edition runs a compiled Haskell configuration. The minimal
app has a fixed keymap and its own state. It never starts the compiler
or a custom executable, even if it finds one from a desktop installation.

## Home Manager

Use one McMonad input for the service and any library that generates
its config. In the flake's inputs, select the branch you are testing.

```nix
mcmonad.url = "github:cognivore/mcmonad/elegance";
```

Include `mcmonad.homeManagerModules.default` in your Home Manager modules.
Inside a module that has `mcmonad` in scope, the desktop setup is

```nix
services.mcmonad = {
  enable = true;
  config = ./mcmonad.hs;
};
```

`config` accepts a file or a directory containing `mcmonad.hs` and an
optional `modules/` tree. Use `configFile` for inline Haskell. Choose one
source, or omit both to keep editing your own file in `~/.config/mcmonad`.
Edit a managed source in your flake and run `home-manager switch`.
The activation builds your program before reloading the login job.

For the fixed-key tiler set the package explicitly. Leave the desktop
configuration, `openCommand`, `later` and `workspaceControl` unset.

```nix
services.mcmonad = {
  enable = true;
  package = mcmonad.packages.aarch64-darwin.mcmonad-app-minimal;
};
```

Both profiles install a matched pair in `~/Applications`. Use
`security find-identity -v -p codesigning` on the Mac that will run them.
Set `services.mcmonad.signingIdentity` to the fingerprint of your signing
certificate. Keep the same identity on upgrades. Switching from Apple
Development to Developer ID can require a new Accessibility grant,
even for the same team. If you leave the setting unset, McMonad looks
for a local `MCMonad` certificate and otherwise keeps the build's original
signatures. Ad-hoc builds can lose their grant when the code changes.

A repeated switch verifies both signatures and leaves matching apps in
place. The desktop still compiles and checks your configuration. It keeps
the current executable when the new program is byte-for-byte identical
and the old file is private. Changing the package or signer installs a
new pair. Changing a managed configuration can restart the job without
replacing either app. Use the [recovery guide](../TROUBLESHOOTING_WITH_NIX.md)
if new windows stop tiling after a switch.

## Standalone desktop

The desktop bundle includes GHC, McMonad, xmonad and xmonad-contrib.
You also need Apple's command line tools to link a program. Use
`xcode-select --install` if this Mac lacks them.

Create `~/.config/mcmonad/mcmonad.hs`. This [first config](../example-configs/reload.hs)
adds an Option-Q reload key, keeps the other desktop keys and turns off
the screen index.

```haskell
import qualified Data.Map.Strict as Map
import MCMonad

main :: IO ()
main = mcmonad defaultConfig
    { mcKeys = \cfg -> Map.insert (modMask cfg, kQ) restart (defaultKeys cfg)
    , ocrIndex = False
    }
```

The example starts with Tall, then Full. The bundled desktop executable
adds ThreeColMid first. To start with that layout in a compiled config,
see [cognivore.hs](../example-configs/cognivore.hs).

Build the file with the installed desktop. These commands assume you
put both apps in `/Applications`. Use `~/Applications` if you chose that
folder. Run the second command only after the first succeeds.

```console
/Applications/MCMonad.app/Contents/MacOS/mcmonad --recompile
/Applications/MCMonad.app/Contents/MacOS/mcmonad-launcher --install
```

The first command stages the build in a private directory, checks the
new program's `--protocol-version` and publishes it for the next launch.
Use `~/.config/mcmonad/modules/` for helper modules. Keeping imports
separate prevents `mcmonad.hs` from shadowing `MCMonad` on a
case-insensitive filesystem.

The second command loads the standalone login job. Once this config is
active, Option-Q runs `restart`. A successful edit replaces just the
Haskell process. A failed build leaves the current desktop running.
Option-Q has no binding in the stock keymap. The
[Sway example](../example-configs/sway.hs) uses Option-Shift-R.

## Recovery

A failed compile or protocol check normally leaves a report in
`~/.config/mcmonad/recompile.log`. It can contain your source and local
paths. A successful build need not erase an earlier failure report.
Correct the first error and rebuild. Empty or repeated workspace names
fail the startup check before a socket opens or a state file changes.

Home Manager's `onRecompileFailure` defaults to `"fail"`. This aborts
activation on a bad build. Home Manager may already have linked the new
source. Restore the previous generation or fix that source before trying
again. The opt-in `"fallback"` policy lets a failed compile or probe
disable the custom program's protocol stamp and start the bundled desktop.
Publication and cleanup failures still stop activation.

To go back to the stock standalone config, keep a backup of your source,
then move the custom program and its `.proto` sidecar out of
`~/.config/mcmonad`. On Apple Silicon the program is named
`mcmonad-aarch64-darwin`. Reload the standalone job. Removing just
`mcmonad.hs` leaves an already compiled program in place. Never write a
protocol stamp by hand.

The desktop reads `mcmonad.state` and `mcmonad.state.extras`. Minimal uses
`minimal.state` and `minimal.state.extras`. Keep a copy of both files
before renaming workspaces. A config that omits an occupied workspace
keeps the previous layout in the profile's `.unknown-workspaces` file.
Stop the matching login job before restoring a backup so a final save
cannot overwrite it.

## Display roles

In the default desktop configuration, each attached display carries a *role* —
primary, secondary, tertiary, or one of three auxiliary ones — and a
workspace belongs to a role, never to "the left" or "the right". Viewing a
workspace shows it on its role's screen and moves focus there (and the
pointer, when focus follows the mouse or the config warps on switch); it is
never pulled onto the screen you happen to be on. While a role's screen is
unplugged its workspaces live on the primary; plug it back and they return,
each screen getting the workspace it showed last. After every view the other
screens are tidied too: a workspace displaced onto a screen it does not
belong to gives way to one that does. A screen with none of its own
workspaces free keeps whatever it has — some workspace must be shown. The default rules:

```haskell
affinity = [ Pin Tertiary ["a"], Pin Secondary ["o"]
           , SplitAcross [Tertiary, Secondary] ["7", "8", "9", "0"] ]
```

`Pin` is what it says. `SplitAcross` cuts the list into as many chunks as roles
and deals them out in order — 7 8 to the tertiary, 9 0 to the secondary —
and with only one of those screens attached the last chunk goes there and
the first returns to the primary. Every workspace no rule names belongs to
the primary. `mcmonad (xmonadClassic defaultConfig)` keeps xmonad's greedy
behaviour instead.

Roles are assigned by mcmonad-core from the arrangement — the main display
is primary, the nearest display to its right secondary, the nearest to its
left tertiary, displays above or below auxiliary, except that the nearest
of those takes secondary or tertiary while no display beside it does — and
remembered per display (by its hardware UUID) once you choose otherwise: type `screen` in
the launcher to see every attached display with its role and pick "make
Secondary" or any other; the choice is kept in the daemon's defaults, and a
role is never held by two displays. Picks made alongside a primary you
chose hold only while that primary is attached: without it the main display
leads, so a laptop kept as secondary beside a desk screen is primary on its
own or with a travel screen, and the travel screen takes its side's role.

## More examples

[Advanced bindings](../example-configs/advanced.hs) use 22 workspaces.
Option-S toggles sticky mode, Option-F toggles a full-size float, and
Option-D summons a terminal scratchpad. Option-P cycles layouts in this
example. It leaves Option-Space free. Option-Shift-C still closes a
window because the shift-to-workspace table excludes `c`.
When combining bindings with `Map.union`, the left map wins.

### Default terminal

McMonad defaults to Ghostty (https://ghostty.org/). If you are using Ghostty (and you should), be aware that its default UX is pretty horrible for a tiling WM setup. Specifically, Ghostty keeps running after you close the last window, which means you will have phantom Ghostty processes cluttering your workspace. The fix is one line in your Ghostty config:

```
quit-after-last-window-closed = true
```

A complete Ghostty configuration that works well with McMonad is also available in my configuration starter pack (https://github.com/geosurge-ai/nixvana-ii/blob/main/imperative-darwin/configs/ghostty/config).

### Keyboard remapping

McMonad defaults to Option as the mod key. If you are a proper Linux / XMonad user who is accustomed to the keybinds and wants the full experience on macOS, you will find my Karabiner configuration (https://github.com/geosurge-ai/nixvana-ii/blob/main/imperative-darwin/configs/karabiner/karabiner.json) to be a nice starter pack for your keybinds. It remaps PC-style shortcuts to macOS equivalents, swaps Fn and Ctrl, adds Right Command + HJKL as arrow keys, and a few other XMonad-flavoured niceties (Option+Shift+Enter spawns a terminal, Option+P opens Spotlight, Option+Shift+C closes a window).
