# A small Rust program, either a single source file or a directory with main.rs.
{ pkgs }:
name: src:
let
  main = if builtins.readFileType src == "directory" then "${src}/main.rs" else src;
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
