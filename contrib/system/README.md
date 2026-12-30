# mcmonad-system

*AI-generated text by GPT-6. Reasoning effort unavailable.*

`MCMonad.System` starts user commands and compiles or restarts a local
Haskell configuration. The user configuration and compiler both run
with the authority of the signed-in user.

## Build with McMonad

Run this command from this repository's root. The host flake supplies the
same compiler, xmonad and runtime it uses for the rest of the desktop.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-system --override-input system "path:$PWD"
```

McMonad also vendors these sources at
https://github.com/cognivore/mcmonad/tree/elegance/contrib/system
