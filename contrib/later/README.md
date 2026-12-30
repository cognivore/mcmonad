# MCLater

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Saves the selected window or region on request and reads the local inbox.
The host can include the separate Later program when building the signed
app. The inbox tests use temporary data and a simulated helper.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input later "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/later
