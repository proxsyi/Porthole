# Porthole

**A local window into native development.**

Open a native macOS development window as an interactive browser preview, without rebuilding your app for the web.

`macOS 15+` · `Swift 6` · `Local-first` · [MIT License](LICENSE)

![Porthole displaying an interactive native SwiftUI sample with accessibility overlays](docs/images/fixture-preview.png)

## Get started

Requires macOS 15 or later and Xcode or the Swift 6 toolchain.

```sh
git clone https://github.com/proxsyi/Porthole.git
cd Porthole
./scripts/build-preview
open "$HOME/Library/Caches/Porthole/Porthole.app"
```

Click **Sample**, then **Open preview** to try a native SwiftUI window without granting screen or accessibility permissions. Use **Stop** to end the session.

## Use with your project

Build your development app separately, then run:

```sh
./scripts/install-project \
  --project /path/to/your/project \
  --app /path/to/YourDevelopmentApp.app
```

From your project directory:

```sh
./.porthole/open
```

1. Launch your development app.
2. Click **Screen Recording** and **App Control** (macOS 27.3 or later) or **Accessibility** (earlier versions) to ask macOS for permission. Grant access if you choose.
3. Click **Find windows**, select the exact development window, and click **Start**.
4. Open the preview in your browser or local design tool.

On macOS 27.3 or later, if App Control shows no prompt, open **System Settings → Privacy & Security → System & App Protection Override → +**, select Porthole, choose **Choose Apps**, select only your development app, and select **Ask First**. Return to Porthole and click App Control again. Do not grant control of all apps. Porthole checks the selected bundle’s permission before each native capture or input. See [Apple’s permission changes](https://developer.apple.com/news?id=oqng0zjk).

The installer adds a local `.porthole/` launcher and configuration, automatically excluded from Git. It never modifies your tracked project files or includes Porthole in production builds. Updating the central Porthole app updates all local installations.

## Gui integration (optional)

Gui supports plain HTML project folders. For a native project, after installing Porthole, run:

```sh
./scripts/install-gui-adapter --project /path/to/native/project
```

Open the resulting `.porthole/gui` folder in Gui. Start the approved native preview in Porthole and connect Gui directly to the token-free `http://127.0.0.1:<port>/` address using its already-running app setting. Paste the link from **Copy link** into Porthole’s same-origin masked connection form, not Gui’s address bar. It is Git-ignored, has no dependencies, and does not recreate the app: actual source remains two directories above it. Pixel selections are visual references, not native SwiftUI source mappings. Stop Porthole to revoke access.

## Features

- **Native preview:** Live frames from the selected window, without a parallel web implementation.
- **Interactive controls:** Click, text entry, scroll and resize where the native target supports them.
- **Accessibility overlay:** Inspect control regions and roles in the browser.
- **Local by design:** An authenticated loopback-only session, explicitly started and stopped.
- **Development-only installation:** Integrate with Git projects without adding a runtime dependency.

## Updates

Official Developer ID–signed releases check for updates on launch and install verified updates automatically. Updates wait until an active preview session ends; both the release feed and archive must pass signature verification. Local development builds check for releases but do not replace themselves with a differently signed application. See [update signing and release instructions](Updates/README.md).

## Security & limitations

Porthole is for **sanitized development windows**, not production accounts, private documents, credentials or other sensitive content. An inaccessible or unsafe accessibility tree blocks capture or input, but accessibility metadata cannot identify every sensitive custom-drawn pixel. Porthole inspects advertised metadata off the UI thread with bounded time and node counts before and after capture. If a standard non-text control has an unavailable optional description and cannot be independently labeled, it is display-only; its input and overlay are blocked. Unknown, sensitive, and unlabeled editable fields still block the preview.

- No screen-wide capture, audio, recording, cloud streaming or public listener.
- Per-session authentication, strict Host/Origin validation and bounded requests. Closing or stopping a session revokes its access.
- Native input stays scoped to the verified target. Unsupported actions are rejected; some apps will be partially interactive or read-only.
- A browser sees native pixels and optional control regions, not a real SwiftUI DOM or source mapping. It does not rewrite Swift code.
- The native sample is verified. Integration with other native windows depends on their accessibility support and requires testing.

## Development

```sh
./scripts/build-preview
./scripts/check-fixture
```

The isolated Chrome + native SwiftUI fixture check verifies pixels, overlays, interaction, resizing, scrolling, request validation and session revocation. It does not access a real user app. The local build is development-signed, not notarized.

Made by [@proxsyi](https://github.com/proxsyi). Licensed under [MIT](LICENSE).
