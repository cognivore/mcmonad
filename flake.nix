{
  description = "mcmonad — mac-native tiling window manager";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    awake.url = "path:./contrib/awake";
    awake.inputs.nixpkgs.follows = "nixpkgs";

    # Source inputs can be replaced independently with a Git revision.
    ask = { url = "path:./contrib/ask"; flake = false; };
    capture = { url = "path:./contrib/capture"; flake = false; };
    index = { url = "path:./contrib/index"; flake = false; };
    later = { url = "path:./contrib/later"; flake = false; };
    launcher = { url = "path:./contrib/launcher"; flake = false; };
    links = { url = "path:./contrib/links"; flake = false; };
    menu = { url = "path:./contrib/menu"; flake = false; };
    notice = { url = "path:./contrib/notice"; flake = false; };
    overlay = { url = "path:./contrib/overlay"; flake = false; };
    query = { url = "path:./contrib/query"; flake = false; };
    search = { url = "path:./contrib/search"; flake = false; };
    timer = { url = "path:./contrib/timer"; flake = false; };
    voice = { url = "path:./contrib/voice"; flake = false; };
  };

  outputs = inputs@{ self, nixpkgs, flake-utils, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        hsPkgs = pkgs.haskellPackages;
      in
      {
        packages = rec {
          mcmonad-kernel = hsPkgs.callCabal2nix "mcmonad-kernel" ./kernel { };
          mcmonad = hsPkgs.callCabal2nix "mcmonad" ./haskell { inherit mcmonad-kernel; };

          # GHC with the mcmonad library available — used by recompile
          # so users can compile ~/.config/mcmonad/mcmonad.hs
          mcmonad-ghc = hsPkgs.ghcWithPackages (hp: [
            mcmonad
            hp.xmonad
            hp.xmonad-contrib
          ]);

          default = if pkgs.stdenv.isDarwin then
            pkgs.symlinkJoin {
              name = "mcmonad";
              paths = [
                self.packages.${system}.mcmonad
                self.packages.${system}.mcmonad-core
              ];
            }
          else
            self.packages.${system}.mcmonad;

        } // pkgs.lib.optionalAttrs pkgs.stdenv.isDarwin (let
          inherit (self.packages.${system}) mcmonad mcmonad-ghc;
        in rec {
          mcmonad-core = import ./nix/swift.nix { inherit pkgs inputs; };
          mcmonad-core-minimal = import ./nix/swift.nix { inherit pkgs; };

          awake = inputs.awake.packages.${system}.default;

          # Built without the later inbox; `mcmonad-app.override { later = …; }`
          # (services.mcmonad.later in home-manager) builds it in.
          mcmonad-app = pkgs.callPackage ./nix/app-bundle.nix {
            inherit mcmonad mcmonad-core mcmonad-ghc awake;
            later = null;
          };
        });

        checks = {
          kernel = self.packages.${system}.mcmonad-kernel;
          brain = self.packages.${system}.mcmonad;
          projection = import ./proof { inherit pkgs; kernel = self.checks.${system}.kernel; };
        } // pkgs.lib.optionalAttrs pkgs.stdenv.isDarwin {
          inherit (self.packages.${system}) mcmonad-core mcmonad-core-minimal awake;
        };

        apps.verify-bundle = {
          type = "app";
          program = builtins.toString (pkgs.writers.writeRust "verify-bundle" {
            rustcArgs = [ "--edition=2021" "-Dwarnings" ];
          } (builtins.readFile ./scripts/verify-bundle.rs));
          meta.description = "Compile the example configs with a standalone pair of McMonad apps";
        };

        devShells.default = pkgs.mkShell {
          packages = [
            (hsPkgs.ghcWithPackages (hp: [
              hp.xmonad
              hp.xmonad-contrib
              hp.X11
              hp.aeson
              hp.network
              hp.QuickCheck
              hp.mtl
              hp.containers
              hp.bytestring
              hp.text
            ]))
            hsPkgs.cabal-install
            hsPkgs.haskell-language-server
            pkgs.cargo
            pkgs.rustc
            pkgs.clippy
            pkgs.jq
            pkgs.socat
            pkgs.gh
          ];
          shellHook = ''
            echo "mcmonad dev shell"
            echo "  Swift: $(swift --version 2>/dev/null | head -1 || echo 'not found')"
            echo "  GHC:   $(ghc --version)"
            echo "  cabal: $(cabal --version | head -1)"
          '';
        };
      }
    ) // {
      homeManagerModules.default = import ./nix/home-manager.nix self;
    };
}
