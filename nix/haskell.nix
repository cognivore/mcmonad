# Cabal owns the dependency graph. Extend the caller's package set so
# every library and the configuration compiler see exactly one GHC.
{ inputs }: hs:
let
  feature = name: {
    name = "mcmonad-${name}";
    value = builtins.path {
      name = "mcmonad-${name}-haskell";
      path = "${inputs.${name}}/haskell";
    };
  };
  sources = {
    mcmonad-kernel = ../kernel;
    mcmonad-runtime = ../runtime;
    mcmonad = ../haskell;
  } // builtins.listToAttrs (map feature [
    "i3" "launcher" "links" "menu" "overlay" "palinchron"
    "query" "sway" "system" "timer" "xmonad"
  ]);
  packages = hs.extend (hs.packageSourceOverrides sources);
in
builtins.intersectAttrs sources packages // {
  mcmonad-ghc = packages.ghcWithPackages (hp: [ hp.mcmonad hp.xmonad hp.xmonad-contrib ]);
}
