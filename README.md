# Porthole

**A local window into native development.**

Porthole opens a real native development window as an interactive localhost preview. The app renders natively; the browser displays live frames and sends constrained actions back to the approved window. It does not turn SwiftUI into HTML, rewrite app code, or become part of the consuming app.

> Development preview · macOS 15+ · Swift / SwiftUI · No runtime dependencies

## Get started

Build once on your Mac (Xcode / Swift 6 required):

```sh
./scripts/build-preview
open "$HOME/Library/Caches/Porthole/Porthole.app"
```

1. Choose **Sample** in Porthole to explore it without any security permissions.
2. Click **Open preview**. Try Increment, the practice text field, scrolling, and resize.
3. Enable **Overlay** to inspect measured control regions.
4. Choose **Stop** in Porthole when finished. Closing the control window also stops access.

The fixture is an actual native SwiftUI window rendered through AppKit. Its driver routes supported actions to the same local fixture model as the native controls. It uses synthetic data only.

## Install into a project

Point Porthole at an exact, built, sanitized development app. No source or release packaging changes are needed. For Basket:

```sh
./scripts/install-project \
  --project "/path/to/your/project" \
  --app "/path/to/YourDevelopmentApp.app"
```

Open that project's local launcher:

```sh
./.porthole/open
```

The installer creates the local target record and launcher under `.porthole/`, adds `/.porthole/` to that repository's **local** `.git/info/exclude`, and verifies Git ignores the installation. It refuses tracked files, unrecognized installations and mismatched app identities. It never edits the tracked `.gitignore` or copies Porthole into the release. Re-run the installer when the app path changes. Updating the central Porthole app updates all installations.

Start your development app yourself. In Porthole, select its project installation, check the two permission indicators (use Settings and Refresh as needed), find and select the exact window, and press Start to approve it. Porthole does not launch or select arbitrary user windows from the web.

## How it works

| Layer | Job |
| --- | --- |
| Native selector | Select one exact development app/window; explicit start, stop and status |
| Window driver | ScreenCaptureKit window-only snapshots; accessibility-tree verification, geometry and constrained native input |
| Local bridge | IPv4 loopback on an ephemeral port, cryptographic per-session bearer, exact Host/Origin checks, bounded requests |
| Browser | Live JPEG frames, click/type/scroll/resize, optional overlay and plain-text disclosure |

The native driver uses public ScreenCaptureKit and Accessibility APIs. A fresh identity/AX check brackets capture and precedes delivery and input. Only the selected window is captured; no screen, microphone, system audio, recordings, or cloud services. A new session uses a new token; the browser removes the fragment from its URL and does not persist the token. Stop invalidates the session and closes the listener. Hidden tabs discard displayed frames and pause polling.

## Permissions and limitations

- **Fixture:** no Screen Recording or Accessibility permissions; real native fixture and its browser workflow tested.
- **Other development apps:** manually grant Screen Recording and Accessibility in System Settings if you choose. Porthole only checks them; it does not request, grant, or bypass them. Real third-party/native target operation needs an explicitly approved test and is **not yet live verified**.
- Only sanitized development windows: no production accounts, credentials, private documents or sensitive custom-drawn content. An inaccessible or uncertain accessibility tree or detected secure/credential field blocks capture/input; AX cannot identify every custom-drawn sensitive pixel. Do not use it to view those surfaces.
- Background input is limited to exact verified Accessibility actions (ordinary controls, selected ordinary text, scrollbars, window size). Process-targeted mouse/key events require the selected native window already focused. Unsupported actions reject; no activation, global event injection, drag, arbitrary key chords, or commands. Some apps therefore remain read-only or partially interactive.
- JPEG snapshots are low-frame-rate development previews, not a lossless video stream. The overlay exposes only normalized regions and roles, not values, labels or semantic source bindings. Gui can inspect the local web frame/overlay, not edit a real SwiftUI view tree through HTML.

## Verify

```sh
./scripts/build-preview
./scripts/check-fixture    # isolated Chrome + actual native sample + local Vision OCR
```

The check proves native pixels, measured control regions, click, text, resize, scroll, token/Host/Origin/action rejection, and disconnect behavior. It uses an isolated headless fixture and browser; no real user app is accessed. The generated development app is signed locally, not notarized or published.

## Project boundaries

Porthole itself is a separate, local development tool. Its consumer installations are ignored and never ship. **Site Foundry** is the design system: selected tokens, UI fragments and reproducible design source belong in the consuming repository, while authoring tooling stays out of production outputs. Future drivers can integrate other native frameworks without altering this bridge or weakening its authorization boundary.

Project: [Porthole on GitHub](https://github.com/proxsyi/Porthole).
