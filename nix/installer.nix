# An ordinary macOS Installer package for local builds. Release signing
# happens outside the Nix store, with the publisher's two certificates.
app:
derivation {
  name = "${app.name}.pkg";
  inherit (app) system;
  builder = "/usr/bin/pkgbuild";
  __impureHostDeps = [ "/usr/bin/pkgbuild" ];
  PATH = "/usr/bin:/bin:/usr/sbin";
  args = [
    "--root" "${app}/Applications"
    "--component-plist" ./installer-components.plist
    "--identifier" "com.mcmonad.pkg"
    "--version" app.version
    "--install-location" "/Applications"
    "--ownership" "recommended"
    (builtins.placeholder "out")
  ];
}
