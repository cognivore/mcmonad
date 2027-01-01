# With no inputs the build sees only the window server and its tests.
{ pkgs, inputs ? null }:
let
  inherit (pkgs) lib;
  desktop = inputs != null;
  host = lib.fileset.toSource {
    root = ../core;
    fileset = lib.fileset.unions ([
      ../core/Package.swift
      ../core/Sources/MCLog
      ../core/Sources/MCLocalSocket
      ../core/Sources/MCWindowModel
      ../core/Sources/MCMonadCore
      ../core/Sources/MCMinimal
      ../core/Tests/Server
    ] ++ lib.optionals desktop [
      ../core/Sources/MCDesktop
      ../core/Sources/MCProcess
      ../core/Tests/Process
    ]);
  };
  # Copy only the language-specific source into the store. Selecting
  # an identical tree from GitHub and from the checkout gives the same path.
  part = name: subdir: {
    name = "Contrib/${name}/${subdir}";
    path = builtins.path {
      name = "mcmonad-${name}-${subdir}";
      path = "${inputs.${name}}/${subdir}";
    };
  };
  source = pkgs.linkFarm "mcmonad-swift" (
    map (name: { inherit name; path = "${host}/${name}"; }) [ "Package.swift" "Sources" "Tests" ]
    ++ lib.optionals desktop (
      lib.concatMap (name:
        [ (part name "swift") ] ++ lib.optional (builtins.pathExists "${inputs.${name}}/checks") (part name "checks")
      ) [
        "ask" "awake" "capture" "index" "later" "launcher" "links"
        "menu" "notice" "overlay" "query" "search" "timer" "voice"
      ] ++ [ (part "links" "wire") (part "links" "helper") (part "voice" "guard") ]
    )
  );
in
derivation {
  inherit (pkgs.stdenv.hostPlatform) system;
  name = "mcmonad-core" + lib.optionalString (!desktop) "-minimal";
  builder = pkgs.writers.writeRust "build-swift" {
    rustcArgs = [ "--edition=2021" "-Dwarnings" ];
  } (builtins.readFile ./build-swift.rs);
  args = [ source (if desktop then "desktop" else "minimal") ];
  __impureHostDeps = [ "/usr/bin" "/Library/Developer/CommandLineTools" "/Applications/Xcode.app" ];
}
