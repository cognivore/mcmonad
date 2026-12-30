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
    i3 = { url = "path:./contrib/i3"; flake = false; };
    index = { url = "path:./contrib/index"; flake = false; };
    later = { url = "path:./contrib/later"; flake = false; };
    launcher = { url = "path:./contrib/launcher"; flake = false; };
    links = { url = "path:./contrib/links"; flake = false; };
    menu = { url = "path:./contrib/menu"; flake = false; };
    notice = { url = "path:./contrib/notice"; flake = false; };
    overlay = { url = "path:./contrib/overlay"; flake = false; };
    palinchron = { url = "path:./contrib/palinchron"; flake = false; };
    query = { url = "path:./contrib/query"; flake = false; };
    search = { url = "path:./contrib/search"; flake = false; };
    sway = { url = "path:./contrib/sway"; flake = false; };
    system = { url = "path:./contrib/system"; flake = false; };
    timer = { url = "path:./contrib/timer"; flake = false; };
    voice = { url = "path:./contrib/voice"; flake = false; };
    xmonad = { url = "path:./contrib/xmonad"; flake = false; };
  };

  outputs = inputs@{ self, nixpkgs, flake-utils, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        hsPkgs = pkgs.haskellPackages;
        brain = self.lib.haskellFor hsPkgs;
        darwin = pkgs.lib.optionalAttrs pkgs.stdenv.isDarwin;
        pair = name: haskell: swift:
          if pkgs.stdenv.isDarwin
          then pkgs.symlinkJoin { inherit name; paths = [ haskell swift ]; }
          else haskell;
        packages = brain // {
          default = pair "mcmonad" brain.mcmonad packages.mcmonad-core;
          mcmonad-minimal = pair "mcmonad-minimal" brain.mcmonad-runtime packages.mcmonad-core-minimal;
        } // darwin {
          mcmonad-core = import ./nix/swift.nix { inherit pkgs inputs; };
          mcmonad-core-minimal = import ./nix/swift.nix { inherit pkgs; };
          awake = inputs.awake.packages.${system}.default;

          mcmonad-installer = import ./nix/installer.nix packages.mcmonad-app;
          mcmonad-installer-minimal = import ./nix/installer.nix packages.mcmonad-app-minimal;
          mcmonad-app-minimal = pkgs.callPackage ./nix/app-bundle.nix {
            mcmonad = brain.mcmonad-runtime;
            mcmonad-core = packages.mcmonad-core-minimal;
          };

          # Built without the later inbox; `mcmonad-app.override { later = …; }`
          # (services.mcmonad.later in home-manager) builds it in.
          mcmonad-app = pkgs.callPackage ./nix/app-bundle.nix {
            inherit (packages) mcmonad mcmonad-core mcmonad-ghc awake;
            later = null;
          };
        };
      in
      {
        inherit packages;
        checks = {
          kernel = packages.mcmonad-kernel;
          runtime = packages.mcmonad-runtime;
          brain = packages.mcmonad;
        } // darwin {
          inherit (packages) mcmonad-core mcmonad-core-minimal awake;
        };

        apps.sign-release = {
          type = "app";
          program = builtins.toString ((import ./nix/rust.nix { inherit pkgs; })
            "mcmonad-sign-release" ./scripts/release);
          meta.description = "Sign both staged apps and check the previous core's designated requirement";
        };

        apps.verify-bundle = {
          type = "app";
          program = builtins.toString ((import ./nix/rust.nix { inherit pkgs; })
            "verify-bundle" ./scripts/verify-bundle.rs);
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
        };
      }
    ) // {
      # Downstream Cabal projects can use their own GHC and package set.
      lib.haskellFor = import ./nix/haskell.nix { inherit inputs; };
      homeManagerModules.default = import ./nix/home-manager.nix self;
    };
}
