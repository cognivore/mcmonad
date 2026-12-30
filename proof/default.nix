# Lean checks the model and emits witnesses. The second derivation runs
# the installed kernel against them, outside the theorem prover.
{ pkgs, kernel }:

let
  inherit (pkgs.stdenv.hostPlatform) system;
  examples = derivation {
    inherit system;
    name = "mcmonad-projection.jsonl";
    builder = "${pkgs.lean4}/bin/lean";
    args = [ "-DwarningAsError=true" "--run" ./Projection.lean (builtins.placeholder "out") ];
  };
  ghc = pkgs.haskellPackages.ghcWithPackages (hp: [ kernel hp.xmonad hp.aeson ]);
in
derivation {
  inherit system;
  name = "mcmonad-projection-check";
  builder = "${ghc}/bin/runghc";
  PATH = pkgs.lib.makeBinPath [ ghc pkgs.coreutils pkgs.stdenv.cc ];
  args = [ "-Wall" "-Werror" ./Compare.hs examples (builtins.placeholder "out") ];
}
