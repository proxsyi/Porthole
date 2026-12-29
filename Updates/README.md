# Porthole update signing

Porthole embeds the pinned, official Sparkle 2.11.1 framework. The public
Ed25519 update-verification key lives in `public-key.txt`. The matching private
key belongs to its dedicated macOS login Keychain account
`com.proxsyi.porthole.sparkle`. Never export, log, or commit the private key;
never reuse the fixture key or Sparkle's unnamed default account. The public key
is not secret. The Keychain may prompt the maintainer when signing release
assets; the maintainer must decide whether to grant access.

The fixed update feed is:

`https://github.com/proxsyi/Porthole/releases/latest/download/appcast.xml`

Both the downloaded appcast and the update archive must have a valid EdDSA
signature. Verification precedes extraction, the feed is bound to the
application bundle identifier, and expiry fallback/key rotation and installer
packages are disabled. No web release-notes JavaScript or system profiling is
enabled. Losing the private key means existing builds cannot accept a replacement
key through the updater: maintain a secure, maintainer-controlled recovery plan
for the Keychain.

## Preparing a release

1. After the maintainer approves a release, explicitly select an unused semantic
   version and a monotonically increasing numeric build number. Package with:

   ```sh
   PORTHOLE_RELEASE_BUILD=1 \
   PORTHOLE_BUILD_ROOT="/absolute/path/to/new-release-build" \
   PORTHOLE_RELEASE_VERSION="<version>" \
   PORTHOLE_RELEASE_BUILD_NUMBER="<build-number>" \
   PORTHOLE_RELEASE_SIGN_IDENTITY="<approved Developer ID Application identity>" \
   ./scripts/build-preview
   ```

   Release mode compiles the release configuration, signs Sparkle's nested helpers
   and the app inside-out per [Sparkle's instructions](https://sparkle-project.org/documentation/sandboxing/#code-signing),
   enables hardened runtime and verifies signatures. It uses a new, separate output
   directory and the fixed production feed and key. It never signs with a guessed
   identity. An ordinary ad-hoc preview cannot self-update to differently signed
   production code.
2. Once explicitly approved, notarize and staple the final Developer ID-signed
   `Porthole.app`. This is a separate release step; the packaging script never
   submits anything for notarization.
3. Run `scripts/prepare-update /path/to/Porthole.app /path/to/new-release-assets`.
   This checks the bundle, matching public key and developer signature, prepares a
   zip and appcast using Sparkle's official signing tool, and verifies both signatures.
   It does not notarize or upload.
4. With release approval, publish the prepared `Porthole-<version>.zip` and
   `appcast.xml` on the GitHub release tagged `v<version>`. Do not modify a signed
   archive or appcast after signing. The latest stable release must include both
   files or update checks fail closed. Never reuse or overwrite an issued build
   number.

Production signing is not part of the isolated automatic-update test.
