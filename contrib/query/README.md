# MCQuery

*AI-generated text by GPT-6. Reasoning effort unavailable.*

Answers workspace and window queries from the local socket. Requests for
the screen containing an ignored window use the brain's attribution
decision. Browser requests pass through the link helper's wire format.

## Build with McMonad

The host declares this library in `core/Package.swift`. Its Nix flake uses
a vendored copy by default. On macOS, run this command from the root of
this checkout to compile it with its host and run the Swift tests.

```
nix build github:cognivore/mcmonad/elegance#mcmonad-core --override-input query "path:$PWD"
```

The Haskell library includes `mcmonadctl` request handling and workspace
planning. The full desktop supplies the client executable. Workspace
control defaults to off. See the draft protocol and permission model in
https://github.com/cognivore/mcmonad/blob/elegance/docs/workspace-control.md

```
nix build github:cognivore/mcmonad/elegance#mcmonad --override-input query "path:$PWD"
```

The corresponding directory in McMonad is
https://github.com/cognivore/mcmonad/tree/elegance/contrib/query
