# mcmonad-xmonad

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Wrap layouts that implement xmonad's pure layout and message methods
with `MCMonad.Compat.XMonadContrib.fromXMonad`. This translates between
macOS point coordinates and the integral X11 rectangle representation.
Layouts requiring a live X server need a different implementation.

## Build with McMonad

Run this command from this repository's root. The host flake supplies the
same compiler, xmonad and runtime it uses for the rest of the desktop.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-xmonad --override-input xmonad "path:$PWD"
```

McMonad also vendors these sources at
https://github.com/cognivore/mcmonad/tree/elegance/contrib/xmonad
