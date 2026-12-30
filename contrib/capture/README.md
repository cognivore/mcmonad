# MCCapture

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Compares pixel strips and reads only changed regions under a pixel budget.
Index reads preserve literal tokens across crops. Whole pictures saved by
Later still use Vision's language correction. The optional Vision check
draws a terminal and a document locally and compares incremental recognition
with a fresh read. It does not sample the screen.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input capture "path:$PWD"
```

For the slow recognition check, run this in the McMonad checkout with Xcode.

```
MCMONAD_VISION_CHECK=1 swift test --package-path core -c release --enable-testable-imports --filter VisionEngineCheck
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/capture
