# Deploying & Distributing Sonoris

## 1. Local Build & Code Signing

Build the release `.app` bundle (compiles Swift, generates programmatic Liquid Glass icons, inlines `Web/` assets into `index.html`, and signs with hardened runtime):

```sh
./build.sh
```

By default `build.sh` signs with the first valid Apple Development certificate in your keychain, or ad-hoc (`-`) if none is present. Override with:

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh
```

> **Note on ad-hoc signing & macOS TCC permissions:** Each time an ad-hoc-signed binary is rebuilt, macOS treats it as a new code identity and may ask you to re-grant **Music Automation**, **Accessibility**, or **Screen & System Audio Recording**. Signing consistently with an Apple Development or Developer ID certificate avoids re-prompts across rebuilds.

> **Gatekeeper on downloaded zips:** Release archives built in CI are ad-hoc signed (not notarized). On first launch, right-click `Sonoris.app` → **Open**, or run `xattr -dr com.apple.quarantine /Applications/Sonoris.app`.

## 2. Release Packaging

Package a distributable zip archive for GitHub Releases:

```sh
ditto -c -k --sequesterRsrc --keepParent build/Sonoris.app build/Sonoris-macos-arm64.zip
shasum -a 256 build/Sonoris-macos-arm64.zip
```

## 3. Networking Modes

| Mode | Reachability | Notes |
| :--- | :--- | :--- |
| **Same Wi-Fi** | Local LAN IP (`http://192.168.x.x:7777`) | Zero VPN required; works immediately on home Wi-Fi. |
| **Bonjour (`.local`)** | `http://<MacName>.local:7777` | Survives DHCP IP changes on local networks; advertised via `_sonoris._tcp`. |
| **Tailscale** | `http://100.x.x.x:7777` | Remote access outside your home Wi-Fi over your private Tailnet. |

> **Local Network permission (macOS 15+):** If your iPhone cannot reach `http://<mac-ip>:7777` on home Wi-Fi, verify **System Settings → Privacy & Security → Local Network → Sonoris** is enabled and check **macOS Firewall**.

### iPhone Home Screen Install (Pair Once)

In iOS Safari, standalone Home Screen PWAs have separate storage (`localStorage`) from Safari tabs. Open the Sonoris URL in Safari, tap **Share → Add to Home Screen**, launch **Sonoris** from your Home Screen, and enter the 6-digit PIN once. (Sonoris also keeps a 2-minute PIN grace window if you paired in Safari first and immediately opened the Home Screen icon.)

### Optional: HTTPS via Tailscale Serve (for Service Worker support)

Safari only activates `navigator.serviceWorker` on `localhost` or `https://` origins. While Sonoris works cleanly over plain HTTP on Wi-Fi and Tailscale (with `gzip`, `ETag`/`304`, and `localStorage` caching), you can optionally expose it over HTTPS on your Tailnet:

```sh
tailscale serve --bg 7777
```

Then open `https://<your-mac>.<tailnet>.ts.net/?key=<access-key>` on iPhone.

## 4. Token & Device Management

- The pairing access key is stored in `com.jerryyong.sonoris` (`sonorisKey`).
- Copy it anytime from the Mac Setup window (**Copy Access Key**), or rotate it via **Devices → Rotate Access Key** or:

```sh
defaults delete com.jerryyong.sonoris sonorisKey
```

- Individual devices can be renamed or removed in one click from either the Mac **Devices** tab or the PWA **Settings → Connected Devices** panel. Removed device IDs persist in `sonoris.revokedDeviceIDs` and are blocked immediately without waiting for token rotation.
