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
  libraries = rec {
    mcmonad-i3 = contrib "i3" { };
    mcmonad-launcher = contrib "launcher" { };
    mcmonad-links = contrib "links" { };
    mcmonad-menu = contrib "menu" { };
    mcmonad-overlay = contrib "overlay" { };
    mcmonad-palinchron = contrib "palinchron" { };
    mcmonad-query = contrib "query" { inherit mcmonad-links; };
    mcmonad-sway = contrib "sway" { inherit mcmonad-i3 mcmonad-system; };
    mcmonad-system = contrib "system" { };
    mcmonad-timer = contrib "timer" { };
    mcmonad-xmonad = contrib "xmonad" { };
  };

  mcmonad = callCabal2nix "mcmonad" ../haskell (libraries // { inherit mcmonad-runtime; });
in
libraries // {
  inherit mcmonad-kernel mcmonad-runtime mcmonad;
  mcmonad-ghc = ghcWithPackages (hp: [ mcmonad hp.xmonad hp.xmonad-contrib ]);
}
