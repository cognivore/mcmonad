{
  description = "mcmonad — mac-native tiling window manager";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        hsPkgs = pkgs.haskellPackages;
      in
      {
        packages = rec {
          mcmonad = hsPkgs.callCabal2nix "mcmonad" ./haskell { };

          # GHC with the mcmonad library available — used by recompile
          # so users can compile ~/.config/mcmonad/mcmonad.hs
          mcmonad-ghc = hsPkgs.ghcWithPackages (hp: [
            mcmonad
            hp.xmonad
            hp.xmonad-contrib
          ]);

          mcmonad-core = pkgs.stdenv.mkDerivation {
            pname = "mcmonad-core";
            version = "0.1.0";
            src = pkgs.lib.cleanSource ./core;

            # Swift must use the system Xcode/CommandLineTools SDK, not the
            # Nix-provided apple-sdk.  We clear the Nix cc-wrapper env that
            # injects the wrong SDK via VFS overlays.
            dontFixup = true;
            buildPhase = ''
              runHook preBuild

              # Clear Nix cc-wrapper environment
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS CC CXX

              export DEVELOPER_DIR=/Library/Developer/CommandLineTools
              export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
              export PATH="/usr/bin:$PATH"

              # Give SPM a writable cache/config directory
              export HOME="$TMPDIR"

              /usr/bin/swift build -c release \
                --package-path . \
                --scratch-path .build \
                --disable-sandbox

              runHook postBuild
            '';
            doCheck = true;
            checkPhase = ''
              runHook preCheck
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/Launcher/ScreenshotCommand.swift \
                Tests/ScreenshotCommandChecks.swift \
                -o .build/screenshot-command-checks
              .build/screenshot-command-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/IPC/Protocol.swift \
                Sources/MCMonadCore/IPC/WorkspaceWindowLookup.swift \
                Sources/MCMonadCore/IPC/ParkGeometry.swift \
                Sources/MCMonadCore/Display/ParkedHome.swift \
                Sources/MCMonadCore/Accessibility/WindowReading.swift \
                Sources/MCMonadCore/Display/ScreenRoleMap.swift \
                Sources/MCMonadCore/Index/TextSearch.swift \
                Sources/MCMonadCore/Launcher/RecentUse.swift \
                Sources/MCMonadCore/Launcher/NewWindowCommand.swift \
                Sources/MCMonadCore/LogTimestamp.swift \
                Sources/MCMonadCore/Launcher/AskProtocol.swift \
                Sources/MCMonadCore/Launcher/AskReceipts.swift \
                Sources/MCMonadCore/Launcher/WhereIsProtocol.swift \
                Sources/MCMonadCore/Launcher/WhatsUp.swift \
                Sources/MCMonadCore/Launcher/ClaudeAccess.swift \
                Sources/MCMonadCore/Launcher/ClaudeRoutes.swift \
                Sources/MCMonadCore/Launcher/CodexAccess.swift \
                Sources/MCMonadCore/Launcher/AskRunner.swift \
                Sources/MCMonadCore/Launcher/WhatsUpCache.swift \
                Tests/LauncherLogicChecks.swift \
                -o .build/launcher-logic-checks
              .build/launcher-logic-checks
              /usr/bin/swiftc -swift-version 6 -O \
                Sources/MCMonadCore/Index/PixelTiles.swift \
                Sources/MCMonadCore/Index/WindowPage.swift \
                Sources/MCMonadCore/Index/TextHistory.swift \
                Sources/MCMonadCore/Index/GlancePolicy.swift \
                Tests/TextHistoryChecks.swift \
                -o .build/text-history-checks
              .build/text-history-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/Display/ScreenRoleMap.swift \
                Tests/ScreenRoleMapChecks.swift \
                -o .build/screen-role-map-checks
              .build/screen-role-map-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/Display/SpaceStep.swift \
                Tests/SpaceStepChecks.swift \
                -o .build/space-step-checks
              .build/space-step-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/Later/LaterModel.swift \
                Sources/MCMonadCore/Later/LaterInbox.swift \
                Tests/LaterChecks.swift \
                -o .build/later-checks
              .build/later-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCMonadCore/Awake/AwakeReport.swift \
                Sources/MCMonadCore/Awake/AwakeController.swift \
                Tests/AwakeChecks.swift \
                -o .build/awake-checks
              .build/awake-checks
              /usr/bin/swiftc -swift-version 6 \
                Sources/MCLinkWire/LinkRequest.swift \
                Sources/MCMonadCore/Links/LinkNoticeText.swift \
                Tests/LinkChecks.swift \
                -o .build/link-checks
              .build/link-checks
              runHook postCheck
            '';
            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin $out/Resources
              cp .build/release/mcmonad-core .build/release/mcmonad-links $out/bin/
              cp Sources/MCMonadCore/Resources/MenuBarIcon.png $out/Resources/
              cp Sources/MCMonadCore/Resources/MenuBarIcon@2x.png $out/Resources/
              runHook postInstall
            '';
            __impureHostDeps = [
              "/usr/bin"
              "/Library/Developer/CommandLineTools"
              "/Applications/Xcode.app"
            ];
          };

          # AI-assisted update (awake: this package, its place in mcmonad-app
          # and the dev shell's Rust): model claude-opus-5-5; reasoning effort
          # unavailable (not exposed by the harness).
          #
          # `awake` and `awake-guard` (./awake, Rust): keep the Mac awake,
          # locked and dark with the lid closed, for a while. Always built
          # into MCMonadCore.app/Contents/Helpers.
          awake = pkgs.rustPlatform.buildRustPackage {
            pname = "awake";
            version = "0.3.0";
            src = pkgs.lib.cleanSource ./awake;
            cargoLock.lockFile = ./awake/Cargo.lock;
            # The libc crate links iconv; take macOS's own, so the binaries
            # carry no /nix/store path into MCMonadCore.app. The fixup phase
            # re-signs them afterwards.
            postInstall = ''
              for b in $out/bin/awake $out/bin/awake-guard; do
                old=$(otool -L "$b" | awk '/\/nix\/store\/.*libiconv/ { print $1 }')
                if [ -n "$old" ]; then
                  install_name_tool -change "$old" /usr/lib/libiconv.2.dylib "$b"
                fi
              done
            '';
            meta = {
              description = "Keep the Mac awake, locked and dark with the lid closed, for a while";
              mainProgram = "awake";
              platforms = pkgs.lib.platforms.darwin;
            };
          };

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

          # Built without the later inbox; `mcmonad-app.override { later = …; }`
          # (services.mcmonad.later in home-manager) builds it in.
          mcmonad-app = pkgs.callPackage ./nix/app-bundle.nix {
            inherit mcmonad mcmonad-core mcmonad-ghc awake;
            later = null;
          };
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
