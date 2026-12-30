flake: { config, lib, pkgs, ... }:

let
  cfg = config.services.mcmonad;
  flakePkgs = flake.packages.${pkgs.stdenv.hostPlatform.system};
  # AI-assisted update (services.mcmonad.later: this binding, the option and
  # its config): model claude-opus-5-5; reasoning effort unavailable (not
  # exposed by the harness).
  # With `later` the app is built with the later inbox in it.
  app = if cfg.later == null then cfg.package else cfg.package.override { inherit (cfg) later; };
  homeDir = config.home.homeDirectory;
  # macOS TCC keys Accessibility entries by binary path + cdhash. Launching
  # directly from /nix/store/<hash>/... accumulates orphan rows in System
  # Settings → Privacy & Security on every home-manager rebuild because the
  # store path changes. We rsync the self-contained .app bundle to a stable
  # user path and point launchd at that path so a single TCC entry per
  # binary is reused across rebuilds.
  bundlePath = "${homeDir}/Applications/MCMonad.app";
  # mcmonad-core ships as a SEPARATE top-level app so TCC gives it its own
  # identity (com.mcmonad.core) — required for the Microphone/Speech prompt to
  # render. Nested inside MCMonad.app it was attributed to com.mcmonad.app (the
  # bash launcher → kTCCErrorDomain Code=5, no prompt). The launcher `open`s it.
  coreBundlePath = "${homeDir}/Applications/MCMonadCore.app";
  # AI-assisted update (awake: this command and the helpers' signatures):
  # model claude-opus-5-5; reasoning effort unavailable (not exposed by the
  # harness).
  # `awake` in a terminal runs the copy inside MCMonadCore.app, because the
  # guard there honours only the `awake` beside it.
  awakeCommand = pkgs.writeShellScriptBin "awake" ''
    exec ${lib.escapeShellArg "${coreBundlePath}/Contents/Helpers/awake"} "$@"
  '';
  # `open` for terminals: links go to mcmonad's helper while the caller is
  # still there to be traced to its workspace (macOS's own `open` has often
  # exited by the time the link arrives). Anything else is macOS's `open`.
  openCommand = pkgs.writeShellScriptBin "open" ''
    links=${lib.escapeShellArg "${coreBundlePath}/Contents/Helpers/MCMonadLinks.app/Contents/MacOS/mcmonad-links"}
    [ $# -gt 0 ] && [ -x "$links" ] || exec /usr/bin/open "$@"
    for arg in "$@"; do
      case $arg in
        http://?*|https://?*) ;;
        *) exec /usr/bin/open "$@" ;;
      esac
    done
    exec "$links" open "$@"
  '';
  configIsDir = cfg.config != null && builtins.readFileType cfg.config == "directory";
  # mcmonad.hs itself: inline text, a single file, or the root of a directory
  # (the directory as a whole is handled separately, below).
  mcmonadHsFile =
    if cfg.configFile != null then {text = cfg.configFile;}
    else if cfg.config != null && !configIsDir then {source = cfg.config;}
    else null;
  # GHC always implicitly searches "." in addition to -i dirs, and macOS's
  # case-insensitive filesystem would then make GHC mistake mcmonad.hs
  # itself for a source file satisfying `import MCMonad` (the library). A
  # bare -i clears that implicit "." before -imodules re-adds just the
  # modules/ subdirectory of extra Haskell modules, if any — decided here
  # at eval time (from the same directory home.file deploys byte-for-byte)
  # rather than with a runtime [ -d ... ] test.
  hasConfigModules =
    configIsDir && builtins.pathExists "${cfg.config}/modules";
  recompileGhcModulesFlag =
    lib.optionalString hasConfigModules "-i -i${homeDir}/.config/mcmonad/modules";

in
{
  options.services.mcmonad = {
    enable = lib.mkEnableOption "mcmonad tiling window manager";

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.lines;
      default = null;
      description = ''
        Contents of ~/.config/mcmonad/mcmonad.hs, given inline as a string —
        managed declaratively. Mutually exclusive with `config`; use that
        instead for a config split across multiple files. When both are
        null, ~/.config/mcmonad is unmanaged (user edits directly).
      '';
      example = lib.literalExpression ''
        '''
        import MCMonad
        main = mcmonad defaultConfig
        '''
      '';
    };

    signingIdentity = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Code-signing identity used to re-sign the bundled binaries on every
        activation (a name or SHA-1 hash, as shown by
        `security find-identity -v -p codesigning`). Signing with a stable
        identity — e.g. your Apple Development or Developer ID certificate —
        gives mcmonad-core a fixed code identity, so TCC grants (Accessibility,
        Microphone, Speech Recognition) persist across rebuilds instead of
        resetting each time the ad-hoc signature's cdhash changes. When null,
        falls back to a self-signed `MCMonad` certificate if one is present,
        otherwise the ad-hoc signature from the build is kept. With an
        identity, the bundles are signed before they are installed: if
        signing fails the activation stops and the installed apps are left
        as they were.
      '';
      example = "Apple Development: you@example.com (TEAMID)";
    };

    config = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Either a single mcmonad.hs file, or a directory containing one —
        managed declaratively at ~/.config/mcmonad/. A directory may also
        hold a modules/ subdirectory of extra .hs files that mcmonad.hs
        imports as ordinary Haskell modules (modules/ is on GHC's search
        path), so the config can be split across files without this module
        needing to know their names. (modules/ has to sit apart from
        mcmonad.hs itself: macOS's case-insensitive filesystem would
        otherwise make GHC mistake mcmonad.hs for a source file satisfying
        `import MCMonad`, the library.) Mutually exclusive with
        `configFile`. When both are null, ~/.config/mcmonad is unmanaged
        (user edits directly).
      '';
      example = lib.literalExpression "./mcmonad-config";
    };

    package = lib.mkPackageOption flakePkgs "mcmonad-app" { };

    workspaceControl = lib.mkEnableOption ''
      local workspace control with mcmonadctl. Processes running as this
      user may inspect managed window IDs, view workspaces and move windows
    '';

    onRecompileFailure = lib.mkOption {
      type = lib.types.enum [ "fallback" "fail" ];
      default = "fail";
      description = ''
        What home-manager activation does when recompiling mcmonad.hs
        fails.

        - "fail" (the default): abort the home-manager switch, so a
          mcmonad.hs that does not compile is caught at once. The
          running window manager is left as it was.
        - "fallback": log a warning, delete the stale custom binary so
          the launcher starts the bundled default config, and let the
          switch succeed. The bundled config has its own workspace
          list: windows saved on workspaces it does not define are
          placed as new on the current one (the saved state is kept as
          mcmonad.state.unknown-workspaces). Choose this only if a
          running default window manager matters more to you than your
          workspace layout.
      '';
    };

    openCommand = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Put an `open` on PATH ahead of macOS's that passes `open <link>` to
        mcmonad together with the terminal it was typed in, for a config
        that sets `linkBrowsers`. Without it, a link opened from a terminal
        is traced to its workspace only when macOS's `open` lives long
        enough. Every other use of `open` runs /usr/bin/open unchanged.
      '';
    };

    later = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      example = lib.literalExpression "beads-mcmonad.packages.\${pkgs.stdenv.hostPlatform.system}.later";
      description = ''
        Build mcmonad with the "later" inbox: `later` from beads-mcmonad,
        bound to its bd. Type `later <note>` (or `todo <note>`) in the
        launcher to save the note, a screenshot of the window you were in
        and that window's text as a beads issue; browse and start them from
        the launcher's Later mode; see the ready count in the menu bar.
        `later` is installed too: `later view` opens the inbox as a page
        with its graph and screenshots, and any bd command works on it
        (`later ready`, `later show <id>`). Null builds mcmonad without it.
        Needs `package` to be overridable with `later`, as the flake's
        mcmonad-app is.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.configFile == null || cfg.config == null;
        message = "services.mcmonad.configFile and services.mcmonad.config are mutually exclusive.";
      }
    ];

    home.packages = [ awakeCommand ] ++ lib.optional cfg.openCommand openCommand
      ++ lib.optional (cfg.later != null) cfg.later
      ++ lib.optional cfg.workspaceControl (pkgs.linkFarm "mcmonadctl" [
        { name = "bin/mcmonadctl"; path = "${flakePkgs.mcmonad}/bin/mcmonadctl"; }
      ]);

    home.file.".config/mcmonad/mcmonad.hs" = lib.mkIf (mcmonadHsFile != null) mcmonadHsFile;
    home.file.".config/mcmonad" = lib.mkIf configIsDir {
      source = cfg.config;
      recursive = true;
    };

    # AI-assisted update (installMcmonadApp, staging and signing): model
    # claude-fable-5-2; reasoning effort unavailable (not exposed by the
    # harness).
    home.activation.installMcmonadApp =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run mkdir -p ${lib.escapeShellArg "${homeDir}/Applications"}

        # A stable code identity is what lets TCC grants (Accessibility,
        # Screen Recording, Microphone, Speech Recognition) survive
        # rebuilds. Every Nix rebuild produces an adhoc binary with a fresh
        # content hash; TCC treats it as a brand-new client at the same
        # path, so the grant does not carry over: mcmonad-core refuses to
        # start and no window is placed until the user grants it again.
        # The identity is services.mcmonad.signingIdentity (an Apple
        # Development / Developer ID cert, by name or SHA-1), or else a
        # self-signed `MCMonad` cert if the keychain has one. With neither,
        # the bundles keep their adhoc signature.
        mcmonad_sign_id=${lib.escapeShellArg (if cfg.signingIdentity != null then cfg.signingIdentity else "")}
        if [ -z "$mcmonad_sign_id" ] && /usr/bin/security find-certificate -c MCMonad >/dev/null 2>&1; then
            mcmonad_sign_id=MCMonad
        fi

        mcmonad_sync() {
            run ${pkgs.rsync}/bin/rsync \
              --archive --checksum --copy-unsafe-links --delete --chmod=u+w \
              "$1/" "$2/"
        }

        if [ -z "$mcmonad_sign_id" ]; then
            mcmonad_sync ${app}/Applications/MCMonad.app ${lib.escapeShellArg bundlePath}
            # mcmonad-core is a SEPARATE top-level app (own TCC identity).
            mcmonad_sync ${app}/Applications/MCMonadCore.app ${lib.escapeShellArg coreBundlePath}
        else
            # With an identity, the bundles are copied and signed in a
            # staging directory, and replace the installed ones only once
            # every signature is made. Signing in place meant a signing
            # failure (the keychain locked, the key not reachable from the
            # session running the switch) left the adhoc store copy
            # installed: on 2026-11-18 that took mcmonad down for five
            # hours and cost the user every grant. Now the activation stops
            # and the installed, working apps are untouched.
            mcmonad_stage=${lib.escapeShellArg "${homeDir}/Applications/.mcmonad-staging"}
            run rm -rf "$mcmonad_stage"
            run mkdir -p "$mcmonad_stage"
            mcmonad_sync ${app}/Applications/MCMonad.app "$mcmonad_stage/MCMonad.app"
            mcmonad_sync ${app}/Applications/MCMonadCore.app "$mcmonad_stage/MCMonadCore.app"

            mcmonad_sign() {
                if ! run /usr/bin/codesign --force --sign "$mcmonad_sign_id" "$@"; then
                    echo "mcmonad: signing with '$mcmonad_sign_id' failed (above); the installed apps are unchanged." >&2
                    echo "mcmonad: unlock the login keychain and run the switch again from a session that can use it." >&2
                    run rm -rf "$mcmonad_stage"
                    exit 1
                fi
            }

            # Dylibs and the haskell binary first, then the helpers, then
            # mcmonad-core LAST, all with the SAME identity so library
            # validation passes. The helpers (later, awake, awake-guard)
            # are nested code in core's bundle: signed before it, with the
            # same identity, which is also what SMAppService needs to run
            # the guard for the app.
            for f in \
                "$mcmonad_stage/MCMonad.app/Contents/Frameworks/"*.dylib \
                "$mcmonad_stage/MCMonad.app/Contents/MacOS/mcmonad" \
                "$mcmonad_stage/MCMonadCore.app/Contents/Helpers/later" \
                "$mcmonad_stage/MCMonadCore.app/Contents/Helpers/awake" \
                "$mcmonad_stage/MCMonadCore.app/Contents/Helpers/awake-guard" \
                "$mcmonad_stage/MCMonadCore.app/Contents/Helpers/MCMonadLinks.app"; do
                [ -e "$f" ] || continue
                mcmonad_sign "$f"
            done
            # Sealing core's SEPARATE TOP-LEVEL bundle (MCMonadCore.app) is
            # what gives com.mcmonad.core a stable, computable designated
            # code requirement, so TCC can present and persist the grants
            # across rebuilds. (Top-level placement is what lets TCC
            # attribute the request to com.mcmonad.core at all; nested
            # inside MCMonad.app it resolved to com.mcmonad.app -> Code=5,
            # no prompt.)
            mcmonad_sign \
                --entitlements "$mcmonad_stage/MCMonad.app/Contents/Resources/mcmonad-core.entitlements" \
                "$mcmonad_stage/MCMonadCore.app"

            mcmonad_sync "$mcmonad_stage/MCMonad.app" ${lib.escapeShellArg bundlePath}
            mcmonad_sync "$mcmonad_stage/MCMonadCore.app" ${lib.escapeShellArg coreBundlePath}
            run rm -rf "$mcmonad_stage"
        fi

        # Register the top-level core app with LaunchServices so TCC resolves
        # its identity to com.mcmonad.core on first launch (belt-and-suspenders;
        # `open` also registers it, but doing it here makes the first prime's
        # mic/speech request attribute correctly without a race).
        lsreg=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
        [ -x "$lsreg" ] && "$lsreg" -f ${lib.escapeShellArg coreBundlePath} 2>/dev/null || true
      '';

    # Recompiling the user's config has to happen AFTER linkGeneration, not
    # merely after writeBoundary. `services.mcmonad.config` is written
    # through home.file, so ~/.config/mcmonad/mcmonad.hs only becomes a
    # symlink to the *new* generation once linkGeneration runs. Both entries
    # sit after writeBoundary, and home-manager is free to order them either
    # way — when installMcmonadApp won the toss it compiled the PREVIOUS
    # generation's config and then kickstarted the daemon, so a changed
    # mcmonad.hs (new workspace names, new bindings) silently didn't reach
    # the running window manager until the *next* switch. Depending on
    # linkGeneration pins the order: link the new source, then compile it,
    # then restart.
    home.activation.recompileMcmonadConfig =
      lib.hm.dag.entryAfter [ "installMcmonadApp" "linkGeneration" ] ''
        # Recompile the user's mcmonad.hs against the freshly installed
        # mcmonad library, so the Mod-q-compiled custom binary stays in
        # lock-step with the bundled IPC protocol. Without this step, an
        # additive IPC change in mcmonad would silently brick anyone who
        # has ever pressed Mod-q: the launcher prefers the custom binary,
        # the custom binary speaks the old protocol, and the Haskell
        # process crash-loops on every new event the bundled core sends.
        # On compile failure, services.mcmonad.onRecompileFailure decides
        # whether activation aborts here or falls back to the bundled
        # binary (deleting the stale custom one + its sidecar) and lets
        # the switch succeed anyway.
        #
        # -fforce-recomp is load-bearing: when only the mcmonad *library*
        # store path changes (mcmonad.hs itself byte-identical, as with a
        # bindings or layout change that lives in the library, not the
        # user config), ghc --make's recompilation checker sees an
        # unchanged source + cached .hi/.o and SKIPS the rebuild. The
        # custom binary then keeps the OLD library's behaviour — old
        # keybindings, old defaults — while still reporting the matching
        # protocol version, so the launcher happily runs it and the new
        # behaviour never reaches the user. Forcing recompilation every
        # activation guarantees the running config tracks the deployed
        # library (e.g. a generated palinchron config picks up new
        # defaultKeys bindings on switch instead of only on a manual
        # Mod-q after the .hi/.o cache is busted).
        mcmonad_hs=${lib.escapeShellArg "${homeDir}/.config/mcmonad/mcmonad.hs"}
        mcmonad_ghc=${lib.escapeShellArg "${bundlePath}/Contents/MacOS/mcmonad-ghc"}
        case "$(uname -m)" in
            arm64) mcmonad_arch=aarch64 ;;
            *)     mcmonad_arch=$(uname -m) ;;
        esac
        mcmonad_bin=${lib.escapeShellArg "${homeDir}/.config/mcmonad"}/mcmonad-''${mcmonad_arch}-darwin
        if [ -f "$mcmonad_hs" ] && [ -x "$mcmonad_ghc" ]; then
            # Bundled GHC's settings file points at /usr/bin/clang (the
            # macOS clang stub), which delegates to whatever DEVELOPER_DIR
            # points at. If the activation inherits DEVELOPER_DIR from a
            # nix dev shell or similar, clang lookup blows up with "tool
            # 'clang' not found". Unset DEVELOPER_DIR (and SDKROOT) so the
            # stub falls back to /Library/Developer/CommandLineTools and
            # finds the real Xcode CLT clang. CLT is a hard dependency
            # for the bundled GHC anyway, since GHC was rewritten to use
            # /usr/bin tools at bundle time.
            if env -u DEVELOPER_DIR -u SDKROOT \
                    "$mcmonad_ghc" --make "$mcmonad_hs" ${recompileGhcModulesFlag} -o "$mcmonad_bin" -fforce-recomp -v0 \
                && "$mcmonad_bin" --protocol-version > "$mcmonad_bin.proto"; then
                :
            else
                echo "mcmonad: recompile failed during home-manager activation" >&2
                ${if cfg.onRecompileFailure == "fail" then ''
                exit 1
                '' else ''
                echo "mcmonad: removing stale custom binary so the launcher falls back to bundled" >&2
                rm -f "$mcmonad_bin" "$mcmonad_bin.proto"
                ''}
            fi
        fi

        # The launchd plist references stable user paths, so home-manager
        # won't reload the agent when only the bundle contents change.
        # Kickstart so the running process picks up the new binaries.
        run launchctl kickstart -k "gui/$(id -u)/org.nix-community.home.mcmonad" 2>/dev/null || true
      '';

    launchd.agents.mcmonad = {
      enable = true;
      config = {
        ProgramArguments = [
          "${bundlePath}/Contents/MacOS/mcmonad-launcher"
          "--daemon"
        ];
        KeepAlive = true;
        EnvironmentVariables.MCMONAD_WORKSPACE_CONTROL = if cfg.workspaceControl then "1" else "0";
        RunAtLoad = true;
        StandardOutPath = "${homeDir}/Library/Logs/mcmonad-launcher.log";
        StandardErrorPath = "${homeDir}/Library/Logs/mcmonad-launcher.log";
      };
    };
  };
}
