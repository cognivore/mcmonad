# mcmonad-i3

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Use `MCMonad.Layout.I3Tree` for horizontal and vertical splits, tabbed
containers and weighted resizing. The tree follows the current stack as
windows enter, leave or move between containers.

## Build with McMonad

Run this command from this repository's root. The host flake supplies the
same compiler, xmonad and runtime it uses for the rest of the desktop.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-i3 --override-input i3 "path:$PWD"
```

McMonad also vendors these sources at
https://github.com/cognivore/mcmonad/tree/elegance/contrib/i3
