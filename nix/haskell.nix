# Use one compiler and the same xmonad throughout, including recompiled configs.
{ pkgs, inputs }:
let
  inherit (pkgs.haskellPackages) callCabal2nix ghcWithPackages;
  mcmonad-kernel = callCabal2nix "mcmonad-kernel" ../kernel { };
  mcmonad-runtime = callCabal2nix "mcmonad-runtime" ../runtime { inherit mcmonad-kernel; };

  contrib = feature: deps: callCabal2nix "mcmonad-${feature}" (builtins.path {
    name = "mcmonad-${feature}-haskell";
    path = "${inputs.${feature}}/haskell";
  }) ({ inherit mcmonad-runtime; } // deps);
  libraries = {
    mcmonad-links = contrib "links" { };
    mcmonad-timer = contrib "timer" { };
  };

  mcmonad = callCabal2nix "mcmonad" ../haskell (libraries // { inherit mcmonad-runtime; });
in
libraries // {
  inherit mcmonad-kernel mcmonad-runtime mcmonad;
  mcmonad-ghc = ghcWithPackages (hp: [ mcmonad hp.xmonad hp.xmonad-contrib ]);
}
