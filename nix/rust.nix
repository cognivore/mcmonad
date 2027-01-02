# A small Rust program, either a single source file or a directory with main.rs.
{ pkgs }:
name: src:
let
  directory = builtins.readFileType src == "directory";
  tree = pkgs.lib.fileset.toSource {
    root = ../scripts;
    fileset = pkgs.lib.fileset.unions ([ src ../scripts/build_id.rs ]
      ++ pkgs.lib.optional (builtins.elem src [ ../scripts/bundle ../scripts/install ../scripts/release ])
        ../scripts/staging.rs);
  };
  main = if directory then "${tree}/${baseNameOf src}/main.rs"
    else if src == ../scripts/verify-bundle.rs then "${tree}/${baseNameOf src}"
    else src;
in
derivation {
  inherit name;
  inherit (pkgs.stdenv.hostPlatform) system;
  builder = "${pkgs.rustc}/bin/rustc";
  PATH = pkgs.lib.makeBinPath [ pkgs.stdenv.cc ];
  args = [
    "--edition=2021" "-Dwarnings" "-O" "-L${pkgs.lib.getLib pkgs.libiconv}/lib"
    "--crate-name" (builtins.replaceStrings [ "-" ] [ "_" ] name)
    main "-o" (builtins.placeholder "out")
  ];
}
