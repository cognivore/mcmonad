# MCMenu

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Presents workspace and window selections, the current permission state and
desktop controls. Selections use the host's callbacks so a menu selection
follows the same workspace rules as a keyboard shortcut.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input menu "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/menu
