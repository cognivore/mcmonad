# Two sibling apps. LaunchServices must attribute Accessibility to the daemon.
{ pkgs, mcmonad, mcmonad-core, mcmonad-ghc ? null, awake ? null, later ? null }:

let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  desktop = mcmonad-ghc != null;
  version = "0.1.0";
  app = "MCMonad.app/Contents";
  core = "MCMonadCore.app/Contents";
  links = "${core}/Helpers/MCMonadLinks.app/Contents";
  rustFlags = [ "--edition=2021" "-Dwarnings" "-O" ];
  rust = name: src: pkgs.writers.writeRust name { rustcArgs = rustFlags; } (builtins.readFile src);
  builder = derivation {
    inherit system;
    name = "mcmonad-bundle";
    builder = "${pkgs.rustc}/bin/rustc";
    PATH = lib.makeBinPath [ pkgs.gcc ];
    args = rustFlags ++ [
      "-L${lib.getLib pkgs.libiconv}/lib" "${../scripts/bundle}/main.rs"
      "-o" (builtins.placeholder "out")
    ];
  };
  plist = id: name: executable: extra:
    pkgs.writeText "${id}-Info.plist" (lib.generators.toPlist { escape = true; } ({
      CFBundleIdentifier = "com.mcmonad.${id}";
      CFBundleName = name;
      CFBundleExecutable = executable;
      CFBundleVersion = version;
      CFBundleShortVersionString = version;
      CFBundlePackageType = "APPL";
      LSMinimumSystemVersion = "14.0";
    } // extra));

  files = {
    "${app}/Info.plist" = plist "app" "MCMonad" "mcmonad-launcher" { LSUIElement = true; };
    "${app}/MacOS/mcmonad-launcher" = rust "mcmonad-launcher" ../scripts/launcher/main.rs;
    "${app}/MacOS/mcmonad" = "${mcmonad}/bin/mcmonad";
    "${core}/MacOS/mcmonad-core" = "${mcmonad-core}/bin/mcmonad-core";
    "${core}/Info.plist" = plist "core" "mcmonad-core" "mcmonad-core" ({
      LSUIElement = true;
    } // lib.optionalAttrs desktop {
      NSMicrophoneUsageDescription = "McMonad listens for commands to launch apps and set timers.";
      NSSpeechRecognitionUsageDescription = "McMonad transcribes launcher commands on this Mac.";
    });
  } // lib.optionalAttrs desktop {
    "${app}/MacOS/mcmonadctl" = "${mcmonad}/bin/mcmonadctl";
    "${app}/MacOS/mcmonad-ghc" = rust "mcmonad-ghc" ../scripts/ghc.rs;
    "${app}/Resources/mcmonad-core.entitlements" = ../core/mcmonad-core.entitlements;
    "${core}/Resources" = "${mcmonad-core}/Resources";
    "${core}/Helpers/awake" = "${awake}/bin/awake";
    "${core}/Helpers/awake-guard" = "${awake}/bin/awake-guard";
    "${core}/Library/LaunchDaemons/com.mcmonad.core.awake-guard.plist" = awake.guardPlist;
    "${links}/MacOS/mcmonad-links" = "${mcmonad-core}/bin/mcmonad-links";
    "${links}/Info.plist" = plist "links" "MCMonad Links" "mcmonad-links" {
      LSBackgroundOnly = true;
      CFBundleURLTypes = [{
        CFBundleURLName = "Web link";
        CFBundleTypeRole = "Viewer";
        CFBundleURLSchemes = [ "http" "https" ];
      }];
    };
  } // lib.optionalAttrs (later != null) {
    "${core}/Helpers/later" = lib.getExe later;
  };
in
assert lib.assertMsg (desktop == (awake != null) && (desktop || later == null))
  "The desktop requires its compiler and awake. The minimal bundle cannot install helpers.";
derivation {
  inherit system builder version;
  name = (if desktop then "MCMonad" else "MCMonad-minimal") + "-${version}";
  files = pkgs.linkFarm "mcmonad-files" files;
  compiler = if desktop then mcmonad-ghc else "";
  PATH = lib.makeBinPath [ pkgs.darwin.cctools pkgs.coreutils ] + ":/usr/bin:/bin";
  __impureHostDeps = [ "/usr/bin/codesign" "/usr/bin/xcrun" ];
}
