# MCIndex

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Schedules OCR on visible workspaces and keeps changes in memory. Screen
Recording permission belongs to the signed Mac app. Disabling indexing
stops capture. The index does not send the text over the window manager
socket or persist the contents of its history.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input index "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/index
