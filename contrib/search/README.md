# MCSearch

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Ranks names and searchable text and orders recognized lines for display.
The code operates on values supplied by the caller. It does not capture
windows, start an application or access a model provider.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input search "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/search
