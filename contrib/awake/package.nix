{ pkgs }:

pkgs.rustPlatform.buildRustPackage {
  pname = "awake";
  version = "0.3.0";
  src = pkgs.lib.fileset.toSource {
    root = ./.;
    fileset = pkgs.lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./native ./core ];
  };
  cargoLock.lockFile = ./Cargo.lock;
  passthru.guardPlist = ./com.mcmonad.core.awake-guard.plist;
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
}
