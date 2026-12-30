# MCTimer

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Displays the running timers supplied by the Haskell process and notifies
it when one fires. Snooze, jump, cancel and dismissal actions return to
that process. Scheduling a reminder does not change the active workspace.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input timer "path:$PWD"
```

`MCMonad.Timer` owns the countdown lifecycle and the activity journal.
Timer changes request an immediate save through the host runtime.
Build the Haskell library separately with

```
nix build github:cognivore/mcmonad/elegance#mcmonad-timer --override-input timer "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/timer
