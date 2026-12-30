# mcmonad-palinchron

*AI-generated text by GPT-6. Reasoning effort unavailable.*

`MCMonad.Palinchron` supplies the 13 personal workspaces and 40 keypad
workspaces used by the full desktop. Each layer specifies three column
colours and a modifier chord. Adding Shift to the keypad chord visits the
workspace. The chord alone sends the focused window there.

## Build with McMonad

Run this command from this repository's root. The host flake supplies the
same compiler, xmonad and runtime it uses for the rest of the desktop.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-palinchron --override-input palinchron "path:$PWD"
```

McMonad also vendors these sources at
https://github.com/cognivore/mcmonad/tree/elegance/contrib/palinchron
