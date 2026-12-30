# MCNotice

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Shows a small notice without taking keyboard focus. Link routing uses it
when opening a link on a hidden workspace. It has no dependency on window
placement or application automation.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input notice "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/notice
