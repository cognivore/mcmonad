# Releasing McMonad for macOS

*AI-generated guide by GPT-6. Reasoning effort unavailable.*

A version tag runs the macOS checks and prepares a draft. The publisher
finishes it on a trusted Apple Silicon Mac. Keep signing keys in the
publisher's keychain. A development ZIP or a local Nix installer does
not carry the identities needed for a public release.

## Build each profile from the tagged checkout

Use a new private staging directory for each profile. The example below
uses the desktop. For minimal, build `.#mcmonad-app-minimal`, use
`--minimal` before the directory in the verifier, and use the
`MCMonad-minimal-` filename prefix.

```console
nix build .#mcmonad-app
mkdir -m 700 stage
/usr/bin/ditto --noextattr --noqtn result/Applications stage/Applications
/bin/chmod -R u+w stage/Applications
```

Use a fresh copy if any check or signing operation fails. Keep only the
two apps from this build under `stage/Applications`.

## Keep the previous core's identity

Use the Developer ID Application certificate fingerprint for
`APP_IDENTITY`. For each profile, extract a trusted signed package from
the last release. Keep the previous core outside the new staging area.

```console
/usr/sbin/pkgutil --expand-full previous.pkg stage/previous
nix run .#sign-release -- --identity "$APP_IDENTITY" --previous stage/previous/Payload/MCMonadCore.app stage/Applications
nix run .#verify-bundle -- stage/Applications
```

The signing command checks the nested code, selected certificate,
entitlements, build identifiers and the previous core's designated
requirement. If that requirement fails, check the signing identity.
Use `--first-signed-release` in place of `--previous PATH` only when
establishing the first signed release. Migrating from an ad-hoc build
can require one fresh grant.

## Package and notarize

Use the numeric release version for `VERSION`, the full Developer ID
Installer certificate name for `INSTALLER_IDENTITY` and an existing
notarytool keychain profile for `NOTARY_PROFILE`. Set `PKG` to a writable
destination outside the payload. For tag `v1.2.3` the two filenames are
`MCMonad-v1.2.3-arm64.pkg` and `MCMonad-minimal-v1.2.3-arm64.pkg`.

```console
/usr/bin/pkgbuild --root stage/Applications --component-plist nix/installer-components.plist --identifier com.mcmonad.pkg --version "$VERSION" --install-location /Applications --ownership recommended --sign "$INSTALLER_IDENTITY" --timestamp "$PKG"
/usr/sbin/pkgutil --check-signature "$PKG"
```

Confirm that the chain starts with the intended Developer ID Installer
certificate. Submit only the final signed package to Apple. Wait for
acceptance before stapling.

```console
xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$PKG"
xcrun stapler validate "$PKG"
/usr/sbin/spctl --assess --type install --verbose=4 "$PKG"
```

[Test the package in Tart](../DEVELOPMENT.md#test-an-upgrade) against
the previous release. Attach the two verified packages to the draft,
check their names and publish. Apple explains the two certificate
classes at https://developer.apple.com/documentation/Security/resolving-common-notarization-issues
and the notarization process at https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/.

## Local upgrade tests

For an offline proof use `--proof --identity "$APP_IDENTITY"` with
`sign-release` on each staged copy. This also accepts an Apple
Development identity. Use `--previous` on the second copy. The proof
uses no secure timestamp. To exercise Installer in a disposable Mac,
run the `pkgbuild` command without `--sign "$INSTALLER_IDENTITY" --timestamp`.
Keep these packages local.
