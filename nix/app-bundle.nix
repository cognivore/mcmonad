# AI-assisted update (the optional `later`: the argument, its copy into
# MCMonadCore.app and its signature): model claude-opus-5-5; reasoning effort
# unavailable (not exposed by the harness).
#
# AI-assisted update (awake: its two programs and the guard's launchd plist
# in MCMonadCore.app, and their signatures): model claude-opus-5-5; reasoning
# effort unavailable (not exposed by the harness).
#
# `later` (beads-mcmonad) is the later inbox's program. Given, it goes into
# MCMonadCore.app/Contents/Helpers, where the daemon looks for it: an app
# built with it has the inbox, one built without it does not.
#
# `awake` (./awake) is always there: `awake` and `awake-guard` go into
# Contents/Helpers, and the guard's plist into Contents/Library/LaunchDaemons,
# where mcmonad-core registers it with SMAppService.
{ pkgs, mcmonad, mcmonad-core, mcmonad-ghc, awake, later ? null }:

let
  resourceDir = ../core/Sources/MCMonadCore/Resources;
  launcherScript = ../scripts/mcmonad-launcher;
  coreEntitlements = ../core/mcmonad-core.entitlements;
  awakeGuardPlist = ../core/LaunchDaemons/com.mcmonad.core.awake-guard.plist;
in

pkgs.stdenv.mkDerivation {
  pname = "MCMonad";
  version = "0.1.0";

  # No source needed — we assemble from built packages
  dontUnpack = true;
  # Prevent Nix's fixup phase from rewriting our carefully set rpaths
  dontFixup = true;

  nativeBuildInputs = [ pkgs.darwin.cctools ];

  buildPhase = ''
    runHook preBuild

    APP="MCMonad.app/Contents"
    mkdir -p "$APP/MacOS" "$APP/Frameworks" "$APP/Resources"

    # --- Binaries ---
    cp ${mcmonad}/bin/mcmonad "$APP/MacOS/mcmonad"
    cp ${launcherScript} "$APP/MacOS/mcmonad-launcher"
    chmod +x "$APP/MacOS/mcmonad-launcher" "$APP/MacOS/mcmonad"

    # mcmonad-core ships as its OWN TOP-LEVEL .app bundle (sibling to
    # MCMonad.app), NOT loose in MacOS/ and NOT nested inside MCMonad.app.
    #
    # Why this is load-bearing for voice (proven empirically in the unified log):
    #   * Loose in MCMonad.app/Contents/MacOS or nested in Contents/Resources/,
    #     TCC attributes the mic/speech request to the ENCLOSING bundle
    #     com.mcmonad.app, whose CFBundleExecutable is the bash launcher. A shell
    #     script can't be code-signed, so TCC cannot build a designated code
    #     requirement → kTCCErrorDomain Code=5 "Failed to get code requirements"
    #     → the prompt never renders and the grant can't be stored.
    #   * Even launched via LaunchServices (`open`), a bundle nested in another
    #     app's Contents/ is still owned by the outer app for TCC → Sub stays
    #     com.mcmonad.app and the request is auto-denied.
    #   * As a TOP-LEVEL bundle, TCC resolves Sub = com.mcmonad.core (its own
    #     signed identity), the Microphone/Speech prompts render, and the grant
    #     persists. (Confirmed: speechStatus=3, micGranted=true under
    #     com.mcmonad.core once top-level.)
    #
    # core has zero /nix dylib deps (only system frameworks + the system Swift
    # runtime), so it stands alone with no Frameworks/ fixup. The bash launcher
    # `open`s this sibling app (LaunchServices launch) and supervises it.
    CORE_APP="MCMonadCore.app/Contents"
    mkdir -p "$CORE_APP/MacOS"
    cp ${mcmonad-core}/bin/mcmonad-core "$CORE_APP/MacOS/mcmonad-core"
    chmod +x "$CORE_APP/MacOS/mcmonad-core"
    mkdir -p "$CORE_APP/Helpers" "$CORE_APP/Library/LaunchDaemons"
    cp ${awake}/bin/awake ${awake}/bin/awake-guard "$CORE_APP/Helpers/"
    chmod +x "$CORE_APP/Helpers/awake" "$CORE_APP/Helpers/awake-guard"
    cp ${awakeGuardPlist} "$CORE_APP/Library/LaunchDaemons/com.mcmonad.core.awake-guard.plist"
    # The default browser while the config names a linkBrowser. A bundle of its
    # own, because macOS hands links only to one that declares the schemes,
    # and background-only, so receiving a link never brings it to the front.
    LINKS_APP="$CORE_APP/Helpers/MCMonadLinks.app/Contents"
    mkdir -p "$LINKS_APP/MacOS"
    cp ${mcmonad-core}/bin/mcmonad-links "$LINKS_APP/MacOS/mcmonad-links"
    chmod +x "$LINKS_APP/MacOS/mcmonad-links"
    cat > "$LINKS_APP/Info.plist" <<'LINKSPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.mcmonad.links</string>
    <key>CFBundleName</key>
    <string>MCMonad Links</string>
    <key>CFBundleExecutable</key>
    <string>mcmonad-links</string>
    <key>CFBundleVersion</key>
    <string>0.1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSBackgroundOnly</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>Web link</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>http</string>
                <string>https</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
LINKSPLIST
    ${pkgs.lib.optionalString (later != null) ''
      cp ${pkgs.lib.getExe later} "$CORE_APP/Helpers/later"
      chmod +x "$CORE_APP/Helpers/later"
    ''}
    cat > "$CORE_APP/Info.plist" <<'COREPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.mcmonad.core</string>
    <key>CFBundleName</key>
    <string>mcmonad-core</string>
    <key>CFBundleExecutable</key>
    <string>mcmonad-core</string>
    <key>CFBundleVersion</key>
    <string>0.1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>mcmonad listens for voice commands to launch apps and set timers from the Spotlight launcher.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>mcmonad transcribes your voice commands on-device to launch apps and set timers from the Spotlight launcher.</string>
</dict>
</plist>
COREPLIST

    # Capture the IPC protocol version from the freshly built binary
    # (its /nix/store dylib refs still resolve at this point in the
    # build — we haven't rewritten them yet). The launcher reads this
    # file at startup to decide whether a Mod-q-compiled custom binary
    # speaks a compatible protocol.
    ${mcmonad}/bin/mcmonad --protocol-version > "$APP/Resources/protocol-version"

    # --- Collect all Nix dylib dependencies recursively ---
    # Walk the binary and every discovered dylib, collecting /nix/store refs
    collect_dylibs() {
      local queue=("$@")
      local seen=()
      local result=()

      while [ ''${#queue[@]} -gt 0 ]; do
        local current="''${queue[0]}"
        queue=("''${queue[@]:1}")

        # Extract /nix/store dylib paths
        local deps
        deps=$(otool -L "$current" 2>/dev/null | grep '/nix/store/' | awk '{print $1}' || true)

        for dep in $deps; do
          # Skip if already seen
          local found=0
          for s in "''${seen[@]+"''${seen[@]}"}"; do
            if [ "$s" = "$dep" ]; then found=1; break; fi
          done
          if [ "$found" -eq 1 ]; then continue; fi

          seen+=("$dep")
          if [ -f "$dep" ]; then
            result+=("$dep")
            queue+=("$dep")
          fi
        done
      done

      printf '%s\n' "''${result[@]+"''${result[@]}"}"
    }

    echo "Collecting dylib dependencies..."
    # Only mcmonad (Haskell) carries /nix dylib deps; mcmonad-core links solely
    # system frameworks + the system Swift runtime, so it is omitted here.
    DYLIBS=$(collect_dylibs "$APP/MacOS/mcmonad")

    # Copy all dylibs into Frameworks/
    for dylib in $DYLIBS; do
      base=$(basename "$dylib")
      echo "  Bundling: $base"
      cp "$dylib" "$APP/Frameworks/$base"
      chmod 755 "$APP/Frameworks/$base"
    done

    # --- Rewrite Nix store dylib refs ---
    # $1: binary path
    # $2: @executable_path or @loader_path prefix to Frameworks/
    rewrite_refs() {
      local target="$1"
      local fw_prefix="''${2:-@executable_path/../Frameworks}"
      local refs
      refs=$(otool -L "$target" 2>/dev/null | grep '/nix/store/' | awk '{print $1}' || true)

      for ref in $refs; do
        local base
        base=$(basename "$ref")
        if [ -f "$APP/Frameworks/$base" ]; then
          install_name_tool -change "$ref" "$fw_prefix/$base" "$target" 2>/dev/null || true
        fi
      done
    }

    # Rewrite the main binaries. (mcmonad-core has no /nix refs to rewrite.)
    echo "Rewriting rpaths in mcmonad..."
    rewrite_refs "$APP/MacOS/mcmonad"

    # Rewrite the dylibs themselves (they reference each other via nix paths)
    for dylib in "$APP/Frameworks/"*.dylib; do
      base=$(basename "$dylib")
      echo "Rewriting rpaths in $base..."
      # Fix the dylib's own install name
      install_name_tool -id "@executable_path/../Frameworks/$base" "$dylib" 2>/dev/null || true
      rewrite_refs "$dylib"
    done

    # ===================================================================
    # Bundle GHC for config recompilation
    # ===================================================================
    echo ""
    echo "=== Bundling GHC for config recompilation ==="

    # Resolve real GHC binary from the ghcWithPackages wrapper script
    REAL_GHC_BIN=$(grep -oE '/nix/store/[a-z0-9]+-ghc-[0-9][^/]*/bin/ghc' ${mcmonad-ghc}/bin/ghc | head -1)
    GHC_VERSION=$($REAL_GHC_BIN --numeric-version)
    GHC_LIBDIR=$($REAL_GHC_BIN --print-libdir)
    echo "  GHC version: $GHC_VERSION"
    echo "  GHC libdir:  $GHC_LIBDIR"

    # GHC_LIBDIR = ghc --print-libdir = .../lib/ghc-VERSION/lib
    # This IS the topdir (contains settings, package.conf.d, etc.)
    # Its parent (.../lib/ghc-VERSION/) has bin/ with support tools.

    # Directory layout in the bundle:
    #   Contents/GHC/bin/ghc                          (real binary)
    #   Contents/GHC/topdir/                          (= GHC libdir, passed via -B)
    #     settings, llvm-targets, llvm-passes
    #     package.conf.d/                             (merged package DB)
    #     <platform>-ghc-VERSION/                     (boot package libs)
    #     packages/                                   (extra package libs)
    #   Contents/GHC/bin/                              (ghc + support tools)
    #     GHC settings references $topdir/../bin/unlit, so support tools
    #     must be alongside the ghc binary under GHC/bin/.

    GHC_BUNDLE="$APP/GHC"
    GHC_TOPDIR="$GHC_BUNDLE/topdir"
    GHC_SUPPORT_SRC="$(dirname "$GHC_LIBDIR")/bin"
    mkdir -p "$GHC_BUNDLE/bin"

    # 1. Copy GHC binary
    cp "$REAL_GHC_BIN" "$GHC_BUNDLE/bin/ghc"
    chmod +x "$GHC_BUNDLE/bin/ghc"

    # 2. Copy GHC libdir (settings, package DBs, boot package libs)
    cp -rL "$GHC_LIBDIR" "$GHC_TOPDIR"
    # Nix store files are read-only; make everything writable for rewriting
    chmod -R u+w "$GHC_BUNDLE"

    # 3a. Copy support tools (unlit, ghc-iserv, etc.) into GHC/bin/
    if [ -d "$GHC_SUPPORT_SRC" ]; then
      for tool in "$GHC_SUPPORT_SRC"/*; do
        [ -f "$tool" ] && cp -L "$tool" "$GHC_BUNDLE/bin/" && chmod +x "$GHC_BUNDLE/bin/$(basename "$tool")"
      done
    fi

    # 3. Rewrite settings to use macOS system tools (Xcode CLT)
    #    GHC settings has lines like: ("C compiler command", "/nix/store/xxx/bin/cc")
    #    Replace /nix/store/.../bin/<tool> with /usr/bin/<tool>
    echo "  Rewriting GHC settings to use system tools..."
    ${pkgs.python3}/bin/python3 -c "
import re, sys
text = open(sys.argv[1]).read()
text = re.sub(r'/nix/store/[^\"]+/bin/([^\"]+)', r'/usr/bin/\1', text)
open(sys.argv[1], 'w').write(text)
" "$GHC_TOPDIR/settings"

    # 4. Relocate the package DB off /nix/store.
    #    `cp -rL "$GHC_LIBDIR"` above already placed every package's .hi/.a/.dylib
    #    in-bundle under topdir/<dyn-platform>/<pkg-id>/ (GHC_LIBDIR is the
    #    ghcWithPackages MERGED libdir, whose platform dir aggregates them). The
    #    ONLY thing still wrong is that the .conf files keep pointing import-dirs/
    #    library-dirs/dynamic-library-dirs at the original /nix/store paths — so
    #    on a machine without that /nix/store, GHC can't find the library and
    #    Mod-q silently does nothing. Repoint each .conf to its in-bundle home,
    #    all relative to ''${pkgroot} (GHC expands it to the dir containing
    #    package.conf.d == topdir) so the bundle works wherever it's installed.
    #
    #    (The previous implementation here was a silent no-op: it read $GWP_PKGDB
    #    from an undefined $GHC_TOPDIR_SRC and wrote to $GHC_TOPDIR/lib/package.conf.d
    #    which doesn't exist — so it rewrote zero configs and shipped a GHC whose
    #    DB was full of dead /nix/store paths. See BUGREPORT-standalone-modq.)
    echo "  Relocating package DB off /nix/store..."
    BUNDLED_PKGDB=$(find "$GHC_TOPDIR" -maxdepth 2 -name package.conf.d -type d | head -1)
    [ -n "$BUNDLED_PKGDB" ] || { echo "FATAL: bundled package.conf.d not found under $GHC_TOPDIR"; exit 1; }
    echo "    package DB: $BUNDLED_PKGDB"

    # The dynamic platform dir holds every libHS*.dylib (e.g.
    # aarch64-osx-ghc-9.10.3-cb67). Derive it from a known boot dylib so the
    # ABI-hash suffix is never hardcoded.
    DYNDIR=$(basename "$(dirname "$(find "$GHC_TOPDIR" -name 'libHSbase-*.dylib' -type f | head -1)")")
    [ -n "$DYNDIR" ] || { echo "FATAL: could not locate the dynamic platform dir (libHSbase*.dylib)"; exit 1; }
    echo "    dynamic platform dir: $DYNDIR"

    # literal ''${pkgroot}; GHC expands it at load time. Built via printf so the
    # ''${ neither triggers nix interpolation nor bash variable expansion.
    PKGROOT=$(printf '%s{pkgroot}' '$')

    for conf in "$BUNDLED_PKGDB"/*.conf; do
      [ -f "$conf" ] || continue
      # Four ordered rewrites per conf — (1) before (3) so the 'links' path isn't
      # half-eaten by the bare '/lib' rule; (2) before (3) so the Haskell
      # '/lib/ghc-<ver>/lib/' prefix wins:
      #   (1) ghcWithPackages 'links' aggregate dir -> in-bundle dynamic platform
      #       dir (holds every libHS*.dylib).
      #   (2) any '<store>/lib/ghc-<ver>/lib/' Haskell prefix -> ''${pkgroot}
      #       (topdir mirrors that layout — the files are already here).
      #   (3) remaining C-library '<store>/lib' dirs -> Contents/Frameworks.
      #   (4) anything else still under /nix/store (include/data/haddock) -> the
      #       same Frameworks dir; harmless, and makes the bundle provably /nix-free.
      # Written to a temp file then mv'd: BSD in-place sed needs an empty backup
      # arg that is hazardous to quote inside a nix indented string (the previous
      # form rendered to broken bash and silently no-op'd the whole relocation).
      sed \
        -e "s|/nix/store/[^/[:space:]]*-with-packages/lib/links|$PKGROOT/$DYNDIR|g" \
        -e "s|/nix/store/[^/[:space:]]*/lib/ghc-$GHC_VERSION/lib/|$PKGROOT/|g" \
        -e "s|/nix/store/[^/[:space:]]*/lib|$PKGROOT/../../Frameworks|g" \
        -e "s|/nix/store/[^[:space:]]*|$PKGROOT/../../Frameworks|g" \
        "$conf" > "$conf.tmp" && mv "$conf.tmp" "$conf"
    done

    # 5. Recache the relocated DB. Fail loudly — a broken DB here is the exact
    #    regression that shipped a Mod-q which silently did nothing.
    echo "  Recaching package DB..."
    REAL_GHC_PKG=$(dirname "$REAL_GHC_BIN")/ghc-pkg
    "$REAL_GHC_PKG" --global-package-db "$BUNDLED_PKGDB" recache

    # 7. Collect dylib dependencies for GHC binary + support tools
    echo "  Collecting GHC dylib dependencies..."
    GHC_EXECUTABLES=()
    for tool in "$GHC_BUNDLE/bin/"*; do
      [ -f "$tool" ] && [ -x "$tool" ] && GHC_EXECUTABLES+=("$tool")
    done

    GHC_DYLIBS=$(collect_dylibs "''${GHC_EXECUTABLES[@]}")
    for dylib in $GHC_DYLIBS; do
      base=$(basename "$dylib")
      if [ ! -f "$APP/Frameworks/$base" ]; then
        echo "    Bundling (GHC): $base"
        cp "$dylib" "$APP/Frameworks/$base"
        chmod 755 "$APP/Frameworks/$base"
      fi
    done

    # 8. Rewrite dylib refs in GHC binary and support tools
    #    GHC/bin/* -> ../../Frameworks/ (up from GHC/bin to Contents)
    echo "  Rewriting rpaths in GHC binaries..."
    for tool in "$GHC_BUNDLE/bin/"*; do
      [ -f "$tool" ] && [ -x "$tool" ] && \
        rewrite_refs "$tool" "@loader_path/../../Frameworks"
    done

    # Also rewrite any new dylibs that were added for GHC
    for dylib in "$APP/Frameworks/"*.dylib; do
      base=$(basename "$dylib")
      install_name_tool -id "@executable_path/../Frameworks/$base" "$dylib" 2>/dev/null || true
      rewrite_refs "$dylib"
    done

    # 9. Create the GHC wrapper. Beyond -B (the relocated topdir with settings +
    #    package DB), it injects the bundle's Frameworks and dynamic-platform
    #    dirs as both link search paths (-L) and runtime rpaths (-optl-Wl,-rpath),
    #    so a config compiled to ~/.config/mcmonad/ links the bundled C libs
    #    (X11/Xft/…) and loads them at runtime no matter where the .app is
    #    installed. $DYNDIR is baked in at build time; \$DIR is resolved at
    #    runtime from the wrapper's own location.
    cat > "$APP/MacOS/mcmonad-ghc" <<GHCWRAPPER
#!/bin/bash
DIR="\$(cd "\$(dirname "\$0")/.." && pwd)"
exec "\$DIR/GHC/bin/ghc" -B"\$DIR/GHC/topdir" \\
    -L"\$DIR/Frameworks" \\
    -optl-Wl,-rpath,"\$DIR/Frameworks" \\
    -optl-Wl,-rpath,"\$DIR/GHC/topdir/$DYNDIR" \\
    "\$@"
GHCWRAPPER
    chmod +x "$APP/MacOS/mcmonad-ghc"

    # 10. The GHC binary has rpath '@loader_path/../lib/aarch64-osx-ghc-9.10.3'
    # baked in at build time, so from bin/ghc it looks for dylibs under
    # Contents/GHC/lib/aarch64-osx-ghc-9.10.3. We bundle the GHC libdir as
    # Contents/GHC/topdir/aarch64-osx-ghc-9.10.3 (because '-B topdir' is
    # what lets ghc find settings, package.conf.d, etc). Without this
    # symlink, `mcmonad-ghc --make` fails with "Library not loaded:
    # @rpath/libHShaskeline...dylib" and the home-manager activation
    # cannot recompile mcmonad.hs against a bumped library — which means
    # every IPC-changing mcmonad upgrade silently bricks Mod-q users.
    ln -s topdir "$GHC_BUNDLE/lib"

    echo "  GHC bundled successfully"

    # ===================================================================
    # Bundle dylibs needed by GHC topdir libraries
    # ===================================================================
    # Haskell runtime + package libs under Contents/GHC/topdir/**.dylib
    # still carry their original /nix/store/... load commands (libffi,
    # gmp, ncurses, libiconv, libX11 et al pulled in by xmonad-contrib).
    # End users without /nix/store hit dyld abort the moment ghc loads
    # one of these — which is every time Mod-q recompiles a user
    # config. Walk the dep graph from every topdir dylib, bundle
    # missing deps into Frameworks/, rewrite refs.
    echo ""
    echo "=== Bundling dylibs for GHC topdir libraries ==="

    TOPDIR_DYLIBS=()
    while IFS= read -r d; do
      TOPDIR_DYLIBS+=("$d")
    done < <(find "$GHC_TOPDIR" -name "*.dylib" -type f)
    echo "  Found ''${#TOPDIR_DYLIBS[@]} topdir dylibs"

    if [ ''${#TOPDIR_DYLIBS[@]} -gt 0 ]; then
      TOPDIR_DEPS=$(collect_dylibs "''${TOPDIR_DYLIBS[@]}")
      for dylib in $TOPDIR_DEPS; do
        base=$(basename "$dylib")
        if [ ! -f "$APP/Frameworks/$base" ]; then
          echo "    Bundling (topdir): $base"
          cp "$dylib" "$APP/Frameworks/$base"
          chmod 755 "$APP/Frameworks/$base"
        fi
      done

      # Rewrite refs in each topdir dylib. Depth from
      # Contents/GHC/topdir/aarch64-osx-ghc-X.Y.Z/foo.dylib to
      # Contents/Frameworks/ is three levels up.
      echo "  Rewriting rpaths in topdir dylibs..."
      for dylib in "''${TOPDIR_DYLIBS[@]}"; do
        rewrite_refs "$dylib" "@loader_path/../../../Frameworks"
      done

      # Newly-bundled libs may themselves reference further /nix/store
      # paths (transitive deps). Sweep Frameworks/ once more.
      for dylib in "$APP/Frameworks/"*.dylib; do
        base=$(basename "$dylib")
        install_name_tool -id "@executable_path/../Frameworks/$base" "$dylib" 2>/dev/null || true
        rewrite_refs "$dylib"
      done

      # Frameworks-to-Frameworks refs went through rewrite_refs with the
      # default @executable_path/../Frameworks/ prefix. That resolves
      # correctly when an executable in MacOS/ loads them — but when
      # ghc (in GHC/bin/) loads libiconv, libiconv's own @executable_path
      # refs point to GHC/Frameworks/ instead of Frameworks/, and dyld
      # aborts. Rewrite inter-Frameworks refs to @loader_path/<base> so
      # they resolve to sibling dylibs regardless of which executable
      # initiated the load.
      echo "  Normalizing Frameworks-internal refs to @loader_path..."
      for dylib in "$APP/Frameworks/"*.dylib; do
        refs=$(otool -L "$dylib" 2>/dev/null | awk 'NR>1 {print $1}' | grep '^@executable_path/\.\./Frameworks/' || true)
        for ref in $refs; do
          base=$(basename "$ref")
          install_name_tool -change "$ref" "@loader_path/$base" "$dylib" 2>/dev/null || true
        done
      done
    fi

    # ===================================================================
    # §4 — make the bundled C libs linkable + loadable from an OUT-OF-BUNDLE
    #      binary (the Mod-q-compiled ~/.config/mcmonad/mcmonad-<arch>-darwin,
    #      which lives outside the .app). Two problems, two fixes:
    #   * `ld -lXft` looks for libXft.dylib, but we only ship libXft.2.dylib
    #     -> add unversioned dev symlinks.
    #   * @executable_path install names resolve relative to the binary being
    #     run; for ~/.config/mcmonad/… that's ~/.config/Frameworks (wrong)
    #     -> give every Frameworks dylib an @rpath id, and have the mcmonad-ghc
    #        wrapper inject the matching absolute -L/-rpath at link time.
    #   In-bundle consumers (mcmonad, the GHC tools, topdir dylibs) reference
    #   these via explicit @executable_path/@loader_path load commands recorded
    #   at bundle time, which the id change does not disturb.
    # ===================================================================
    echo ""
    echo "=== §4: making Frameworks dylibs linkable from outside the bundle ==="
    echo "  Adding unversioned dev symlinks (libXft.2.dylib -> libXft.dylib)..."
    for dylib in "$APP/Frameworks/"*.dylib; do
      [ -L "$dylib" ] && continue
      base=$(basename "$dylib")
      unversioned=$(echo "$base" | sed -E 's/(\.[0-9]+)+\.dylib$/.dylib/')
      if [ "$unversioned" != "$base" ] && [ ! -e "$APP/Frameworks/$unversioned" ]; then
        ln -s "$base" "$APP/Frameworks/$unversioned"
      fi
    done
    echo "  Setting @rpath install names on Frameworks dylibs..."
    for dylib in "$APP/Frameworks/"*.dylib; do
      [ -L "$dylib" ] && continue
      base=$(basename "$dylib")
      install_name_tool -id "@rpath/$base" "$dylib" 2>/dev/null || true
    done

    # ===================================================================
    # Verify no remaining /nix/store references in load commands
    # ===================================================================
    echo ""
    echo "Verifying no remaining /nix/store references in binaries..."
    REMAINING=0
    ALL_BINARIES=("$APP/MacOS/mcmonad" "MCMonadCore.app/Contents/MacOS/mcmonad-core"
                  "MCMonadCore.app/Contents/Helpers/awake" "MCMonadCore.app/Contents/Helpers/awake-guard"
                  "MCMonadCore.app/Contents/Helpers/MCMonadLinks.app/Contents/MacOS/mcmonad-links")
    [ -e "MCMonadCore.app/Contents/Helpers/later" ] && ALL_BINARIES+=("MCMonadCore.app/Contents/Helpers/later")
    for tool in "$GHC_BUNDLE/bin/"*; do
      [ -f "$tool" ] && [ -x "$tool" ] && ALL_BINARIES+=("$tool")
    done
    # Include topdir dylibs in the scan — they ship the Haskell runtime
    # and are loaded on every recompile.
    ALL_TARGETS=("''${ALL_BINARIES[@]}")
    for d in "''${TOPDIR_DYLIBS[@]+"''${TOPDIR_DYLIBS[@]}"}"; do
      ALL_TARGETS+=("$d")
    done
    for fw in "$APP/Frameworks/"*.dylib; do
      ALL_TARGETS+=("$fw")
    done
    for f in "''${ALL_TARGETS[@]}"; do
      refs=$(otool -L "$f" 2>/dev/null | grep '/nix/store/' || true)
      if [ -n "$refs" ]; then
        echo "ERROR: $(basename "$f") still has nix store refs:"
        echo "$refs"
        REMAINING=1
      fi
    done
    if [ "$REMAINING" -eq 1 ]; then
      echo "FATAL: Failed to rewrite all nix store references"
      exit 1
    fi
    echo "All clear."

    # --- §3 fix: the otool guard above inspects only Mach-O load commands. The
    #     ORIGINAL regression — a package DB whose import-dirs all pointed at dead
    #     /nix/store paths — has no Mach-O footprint, so it sailed through and
    #     shipped a GHC that silently couldn't compile any config. Guard the DB
    #     text too, AND prove every package resolves its files in-bundle. ---
    echo "Verifying the package DB is /nix-free and resolves in-bundle..."
    DB_NIXREFS=$(grep -l '/nix/store' "$BUNDLED_PKGDB"/*.conf 2>/dev/null || true)
    if [ -n "$DB_NIXREFS" ]; then
      echo "FATAL: these package .conf files still reference /nix/store:"
      echo "$DB_NIXREFS"
      echo "       A standalone .app would fail to recompile user configs (Mod-q)."
      exit 1
    fi
    DB_BADPKGS=$("$REAL_GHC_PKG" --global-package-db "$BUNDLED_PKGDB" check 2>&1 \
                   | grep -iE 'cannot find|missing|unusable' || true)
    if [ -n "$DB_BADPKGS" ]; then
      echo "FATAL: bundled package DB does not resolve in-bundle:"
      echo "$DB_BADPKGS"
      exit 1
    fi
    echo "Package DB OK — self-contained."

    # --- Info.plist ---
    cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.mcmonad.app</string>
    <key>CFBundleName</key>
    <string>MCMonad</string>
    <key>CFBundleExecutable</key>
    <string>mcmonad-launcher</string>
    <key>CFBundleVersion</key>
    <string>0.1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>mcmonad listens for voice commands to launch apps and set timers from the Spotlight launcher.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>mcmonad transcribes your voice commands on-device to launch apps and set timers from the Spotlight launcher.</string>
</dict>
</plist>
PLIST

    # --- Resources ---
    cp ${resourceDir}/MenuBarIcon.png "$APP/Resources/MenuBarIcon.png"
    cp "${resourceDir}/MenuBarIcon@2x.png" "$APP/Resources/MenuBarIcon@2x.png"

    # Microphone/Speech entitlements — applied to MCMonadCore.app at sign time.
    cp ${coreEntitlements} "$APP/Resources/mcmonad-core.entitlements"

    # --- Ad-hoc codesign ---
    # Every binary/dylib whose load commands we rewrote with
    # install_name_tool needs to be re-signed, or macOS SIGKILLs the
    # process before dyld even resolves symbols. Include topdir dylibs:
    # they're loaded transitively by the bundled GHC during Mod-q
    # recompilation, and rewriting their refs invalidated whatever
    # signature Nix gave them.
    echo "Codesigning..."
    for f in "$APP/Frameworks/"*.dylib; do
      [ -L "$f" ] && continue   # skip the unversioned dev symlinks (§4)
      /usr/bin/codesign --force --sign - "$f"
    done
    /usr/bin/codesign --force --sign - "$APP/MacOS/mcmonad"
    # Sign core's TOP-LEVEL bundle with the microphone entitlement. Signing the
    # .app seals the bundle + its main executable, which gives com.mcmonad.core
    # a computable designated code requirement — the thing TCC needs to present
    # and persist the mic/speech grant. home-manager re-signs this bundle with a
    # stable cert so the grant survives rebuilds.
    # Nested code is signed before the bundle that seals it.
    for helper in later awake awake-guard MCMonadLinks.app; do
      if [ -e "MCMonadCore.app/Contents/Helpers/$helper" ]; then
        /usr/bin/codesign --force --sign - "MCMonadCore.app/Contents/Helpers/$helper"
      fi
    done
    /usr/bin/codesign --force --sign - --entitlements ${coreEntitlements} \
      "MCMonadCore.app"
    for tool in "$GHC_BUNDLE/bin/"*; do
      [ -f "$tool" ] && [ -x "$tool" ] && \
        /usr/bin/codesign --force --sign - "$tool"
    done
    for d in "''${TOPDIR_DYLIBS[@]+"''${TOPDIR_DYLIBS[@]}"}"; do
      /usr/bin/codesign --force --sign - "$d"
    done

    echo "Built MCMonad.app"

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/Applications
    cp -r MCMonad.app $out/Applications/
    # mcmonad-core ships as a SEPARATE top-level app (its own TCC identity
    # com.mcmonad.core — required for the mic/speech prompt to render). The
    # launcher inside MCMonad.app `open`s this sibling.
    cp -r MCMonadCore.app $out/Applications/
    runHook postInstall
  '';

  __impureHostDeps = [
    "/usr/bin/codesign"
    "/usr/bin/xcrun"
  ];
}
