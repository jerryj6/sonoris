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

### Optional: HTTPS via Tailscale Serve (for Service Worker support)

Safari only activates `navigator.serviceWorker` on `localhost` or `https://` origins. While Sonoris works cleanly over plain HTTP on Wi-Fi and Tailscale (with `localStorage` instant-boot caching), you can optionally expose it over HTTPS on your Tailnet:

```sh
tailscale serve --bg 7777
```

Then open `https://<your-mac>.<tailnet>.ts.net/?key=<access-key>` on iPhone.

## 4. Token & Device Management

- The pairing access key is stored in `com.jerryyong.sonoris` (`sonorisKey`).
- Rotate the key anytime via **Setup → Devices → Rotate Access Key** or:

```sh
defaults delete com.jerryyong.sonoris sonorisKey
```

- Individual devices can be renamed or revoked from either the Mac **Devices** tab or the PWA **Settings → Connected Devices** panel.
