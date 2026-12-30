flake: { config, lib, pkgs, ... }:

let
  cfg = config.services.mcmonad;
  flakePkgs = flake.packages.${pkgs.stdenv.hostPlatform.system};
  desktop = (cfg.package.mcmonadProfile or "desktop") == "desktop";
  app = if cfg.later == null || !desktop then cfg.package
        else cfg.package.override { inherit (cfg) later; };
  homeDir = config.home.homeDirectory;
  # Keep both app paths stable for LaunchServices and Accessibility.
  bundlePath = "${homeDir}/Applications/MCMonad.app";
  rust = import ./rust.nix { inherit pkgs; };
  installer = rust "mcmonad-install" ../scripts/install;
  forward = rust "mcmonad-forward" ../scripts/forward.rs;
  commands = pkgs.linkFarm "mcmonad-commands" ({
    "bin/awake" = forward;
  } // lib.optionalAttrs cfg.openCommand {
    "bin/open" = forward;
  } // lib.optionalAttrs cfg.workspaceControl {
    "bin/mcmonadctl" = "${app}/Applications/MCMonad.app/Contents/MacOS/mcmonadctl";
  });

  configIsDir = cfg.config != null && builtins.readFileType cfg.config == "directory";
  # mcmonad.hs itself: inline text, a single file, or the root of a directory
  # (the directory as a whole is handled separately, below).
  mcmonadHsFile =
    if cfg.configFile != null then {text = cfg.configFile;}
    else if cfg.config != null && !configIsDir then {source = cfg.config;}
    else null;
  configSource =
    if cfg.config != null then builtins.path { path = cfg.config; name = "mcmonad-config"; }
    else if cfg.configFile != null then cfg.configFile else "";
  identity = if cfg.signingIdentity == null then "" else cfg.signingIdentity;
  activate = action: lib.escapeShellArgs [
    "run" installer action "${app}/Applications" identity
  ];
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
        - "fallback": log a warning, disable the stale custom binary so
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
      {
        assertion = desktop || (cfg.config == null && cfg.configFile == null && cfg.later == null
          && !cfg.workspaceControl && !cfg.openCommand);
        message = "The minimal package has fixed bindings and no compiler or helpers. Use mcmonad-app for a custom configuration, later, workspace control or open.";
      }
    ];

    home.packages = lib.optional desktop commands ++ lib.optional (cfg.later != null) cfg.later;

    home.file.".config/mcmonad/mcmonad.hs" = lib.mkIf (mcmonadHsFile != null) mcmonadHsFile;
    home.file.".config/mcmonad" = lib.mkIf configIsDir {
      source = cfg.config;
      recursive = true;
    };

    # Check the immutable input before linking. Publish both signed apps and
    # compile the new source together, before launchd reads its updated plist.
    home.activation.installMcmonadApp =
      lib.hm.dag.entryBefore [ "linkGeneration" ] (activate "check");
    home.activation.recompileMcmonadConfig =
      lib.hm.dag.entryBetween [ "setupLaunchAgents" ] [ "installMcmonadApp" "linkGeneration" ]
        (activate cfg.onRecompileFailure);

    launchd.agents.mcmonad = {
      enable = true;
      config = {
        ProgramArguments = [
          "${bundlePath}/Contents/MacOS/mcmonad-launcher"
          "--daemon"
        ];
        KeepAlive = true;
        EnvironmentVariables = {
          MCMONAD_WORKSPACE_CONTROL = if cfg.workspaceControl then "1" else "0";
          # launchd observes a new plist even though the installed path is stable.
          RESTART_ON = lib.mkDefault (builtins.hashString "sha256"
            (builtins.toJSON [ app configSource identity cfg.onRecompileFailure ]));
        };
        RunAtLoad = true;
        StandardOutPath = "${homeDir}/Library/Logs/mcmonad-launcher.log";
        StandardErrorPath = "${homeDir}/Library/Logs/mcmonad-launcher.log";
      };
    };
  };
}
