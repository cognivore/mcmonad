# MCOverlay

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Draws click-through AppKit panels for the reported window geometry. When
the user enables diagnostics, it can show how the actual frame differs
from the requested frame. The host supplies bounds and a bridge probe.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input overlay "path:$PWD"
```

`MCMonad.Overlay` builds the workspace snapshot and attributes ignored
windows to displays. `MCMonad.Debug` controls when the daemon draws it.
Build the Haskell library separately with

```
nix build github:cognivore/mcmonad/elegance#mcmonad-overlay --override-input overlay "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/overlay
