# MCVoice

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Provides the launcher's microphone input. The application embeds the
microphone and speech usage descriptions in the signed daemon. A small
Objective-C guard handles exceptions from the native audio API.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input voice "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/voice
