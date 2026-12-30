# Troubleshooting a Home Manager install

*AI-assisted update by GPT-6. Reasoning effort unavailable.*

## Check the generation

Run `home-manager generations` and note the current and previous entries.
Use the [configuration guide](docs/configuring.md) to check which profile
and source your flake selects. For a local checkout, `nix flake metadata`
shows its inputs. A pinned consumer needs a lock update to see a branch
change.

Home Manager installs two sibling apps under `~/Applications`. The launcher
lives in `MCMonad.app`. Grant Accessibility to `MCMonadCore.app`. Keep
the same signing identity on upgrades. Use one login job at a time.

## Check the login job

```console
launchctl print "gui/$(id -u)/org.nix-community.home.mcmonad"
```

Look for `state = running` and a stable supervisor PID. The standalone
job is `com.mcmonad.agent`. If you previously installed that copy,
remove its job with the standalone launcher's `--uninstall` option
before switching to Home Manager. Avoid terminating every process
whose name contains McMonad.

| Symptom | First place to look |
|---|---|
| A custom binding is missing | `~/Library/Logs/mcmonad-launcher.log` records the selected program and any protocol mismatch. |
| Compilation failed | `~/.config/mcmonad/recompile.log` contains the last recorded compiler or probe failure. It can contain private source. |
| A workspace, layout or application is missing | `~/Library/Logs/mcmonad.log` records restore counts and rejected layouts. Check that the profile and workspace names match. |
| An app refuses to resize | `~/Library/Logs/mcmonad-core.log` records Accessibility failures and frame discrepancies. Applications can enforce their own minimum size. |
| `mcmonadctl` cannot connect | Check `services.mcmonad.workspaceControl`, the loaded job and `type -a mcmonadctl` for an older copy on PATH. |

## Old windows work but a new application stays untiled

Check whether the running core still maps the installed file. A process
can keep its old command line after an installer has removed its executable.
Even with a checked Accessibility box, macOS can then deny access to a
newly started application.

```console
/usr/sbin/lsof -nP -a -d txt -t -- "$HOME/Applications/MCMonadCore.app/Contents/MacOS/mcmonad-core"
/usr/bin/codesign --verify --strict --deep "$HOME/Applications/MCMonadCore.app"
```

The first command should list the running core PID. If it does not, check
the signature and the installed pair before restarting. For a verified
Home Manager pair with a stale job, restart only that job.

```console
/bin/launchctl bootout --wait "gui/$(id -u)/org.nix-community.home.mcmonad"
/bin/launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/org.nix-community.home.mcmonad.plist"
```

Run the second command after the first succeeds. Verify the new PID,
then open a fresh terminal. Keep the existing grant when the signer is
unchanged. If you intentionally changed signers, check Privacy & Security
for the new **MCMonadCore** entry.

## Recover a previous desktop

Use the earlier generation's `activate` program to restore the apps, source
and launch agent together. If activation failed after file linking, a
previous app can still be paired with a new source file on disk. Verify
the job, compiler result and both app signatures after recovery.

The state directory is `~/.config/mcmonad`. Preserve the main file and its
extras together. A readable previous session is copied to `.prev` on
startup. Recovery files use `.bak` or `.unknown-workspaces` with an
additional suffix when needed. Stop the matching agent and preserve the
current pair before restoring files. Only live windows with matching
window and process IDs can be restored exactly.
