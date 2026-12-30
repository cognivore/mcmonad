# MCLauncher

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Owns the launcher panel, selection and command handling. Search, voice
input, timers, capture and application focus are provided by other modules.
Window selections return to the Haskell process for workspace placement.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input launcher "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/launcher
