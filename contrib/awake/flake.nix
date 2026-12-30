{
  description = "McMonad contrib — bounded keep-awake sessions and the macOS sleep guard";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      darwin = nixpkgs.lib.genAttrs [ "aarch64-darwin" "x86_64-darwin" ];
    in {
      packages = darwin (system: {
        default = import ./package.nix { pkgs = nixpkgs.legacyPackages.${system}; };
      });
      checks = darwin (system: { inherit (self.packages.${system}) default; });
    };
}
