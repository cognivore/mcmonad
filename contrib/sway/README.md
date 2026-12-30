# mcmonad-sway

*AI-generated text by GPT-6. Reasoning effort unavailable.*

`MCMonad.Sway.withSway` installs a tree layout and keys for modes,
directional focus, movement, scratchpads and workspace affinity.
The layout itself lives in `mcmonad-i3`.

## Build with McMonad

Run this command from this repository's root. The host flake supplies the
same compiler, xmonad and runtime it uses for the rest of the desktop.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-sway --override-input sway "path:$PWD"
```

McMonad also vendors these sources at
https://github.com/cognivore/mcmonad/tree/elegance/contrib/sway
