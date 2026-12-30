# MCAsk

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Runs confirmed searches through the configured local CLIs. OpenAI is first,
Anthropic is the fallback. A receipt keeps the outcome and token counts.
It excludes screen text, prompts, model responses and credentials. Background
summaries require their own opt-in. The runner tests use synthetic output.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input ask "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/ask
