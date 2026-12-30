# MCLinks

*AI-generated text by GPT-6. Reasoning effort unavailable.*

The background helper receives a web link and identifies its sender.
The daemon retains the URL locally and requests a placement decision using
only an opaque request number and window metadata. The URL stays out of
the Haskell socket and logs. Browser handling is opt-in.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input links "path:$PWD"
```

`MCMonad.Links` selects a window or a workspace for the caller. It can
wait for a new browser window and remember the previous browser choice.
Build the Haskell library separately with

```
nix build github:cognivore/mcmonad/elegance#mcmonad-links --override-input links "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/links
