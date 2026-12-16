# KeyArc

[English](README.md) · [简体中文](README.zh-CN.md)

KeyArc (键芒) is a macOS menu bar app for remapping keys, reversing a mouse wheel, and running shortcuts with right-button gestures. Version 0.3.0 requires macOS 27 or later. The published DMG is for Apple silicon.

[Website](https://anoninz.github.io/KeyArc/) · [Download the latest release](https://github.com/Anoninz/KeyArc/releases/latest)

## What KeyArc does

- **Keyboard remapping.** Send a different key, shortcut, or media action such as play/pause or volume. The four-column rules table shows the source, output, description, and actions. Add a description or disable a rule without deleting it. Record shortcuts in the editor or pick their keys and modifiers manually.
- **Mouse wheel reversal.** Reverse vertical scrolling for the mouse wheel while the trackpad keeps the system direction. Settings show the current macOS Natural Scrolling preference and explain how the mouse and trackpad will behave.
- **Right-button gestures.** Hold the right button and draw to send shortcuts or media keys. A regular right click still opens the context menu. Import eight common gestures, practice in the editor, and optionally show the live trail and matching action. To keep native right-button dragging in games or 3D apps, add an exclusion from the running apps visible in ⌘Tab, or hold a modifier before dragging.
- **At-a-glance status.** The keyboard and mouse portions of the menu bar icon light up independently. The settings sidebar shows which features are running or need attention. The app can follow the system language or use English or Simplified Chinese.
- **Rules shared across Macs.** The default folder is `~/.configs/KeyArc`. To sync through iCloud Drive, choose the same folder on each Mac. The folder contains `rules.json` and `gestures.json`, including gesture exclusions. Enable features and grant permission separately on each Mac.

See the [example keyboard rules](Resources/example-rules.json) and [eight example gestures](Resources/example-gestures.json) for the configuration format. The editor also opens older rules, including gesture files that contain only an array.

## Install and authorize

1. Open the [release DMG](https://github.com/Anoninz/KeyArc/releases/latest), drag KeyArc to Applications, and open it there.
2. If macOS says it cannot verify the app, confirm you downloaded it from the project's release. Open **System Settings → Privacy & Security**, choose **Open Anyway**, and confirm. [Apple’s instructions](https://support.apple.com/en-us/102445)
3. In **Settings → General → Input Permission**, follow the authorization prompt. On macOS versions that use the Accessibility guide, drag the app from the guide into the Accessibility list and enable it. Return to KeyArc and click **Check Again**.
4. Add a rule in **Keyboard**, or configure scroll reversal and gestures in **Mouse**. You can change the rules folder in **General**. If you hide the menu bar icon, open KeyArc from Applications or Spotlight to return to Settings.

### Move to 0.3.0 and update later

For the first upgrade to KeyArc 0.3.0, quit the previous app and install the new DMG manually. KeyArc copies your saved rules path and app preferences once, and can reuse the previous default rules folder in place. The new bundle identifier may require macOS authorization and **Launch at Login** approval again on each Mac.

The macOS release build checks for newer releases daily and downloads the matching DMG. Open the downloaded installer from the update prompt, the menu bar, or **Settings → About**. Drag the newer KeyArc to Applications, choose **Replace**, and reopen it. **About** also has a manual update check and a releases link.

## Device sharing

On macOS, KeyArc stores the device certificate and private key in `~/Library/Application Support/KeyArc/KVM/identity.json` with owner-only permissions (`0600`). When upgrading from a version that used Keychain, KeyArc generates a new identity without reading the old one. Pair your devices again once. Later app replacements reuse the file.

On your Mac, open **Settings → Device Sharing** and enable sharing. On the Windows PC, extract the portable release ZIP, run **KeyArc.exe**, and open Settings from the tray. Pair from the nearby list or enter the PC's IP and port, then compare the short fingerprints before allowing the request. The default port is 47823. The first release controls the Windows desktop and launchers. Use the PC's local controls after entering a game.

Move to the configured screen edge, use a device shortcut, or switch from a script. New installations use **⌃⌥⌘⎋** (Control + Option + Command + Escape) on Mac and **Ctrl + Alt + Shift + Esc** on Windows. Existing shortcuts are preserved. Windows Settings uses the system [Evergreen WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/). The native tray and pairing prompt work when the Runtime is missing. Sign-in startup is optional and runs with the current user's permissions.

```sh
/Applications/KeyArc.app/Contents/MacOS/KeyArc kvm switch windows-pc --json
/Applications/KeyArc.app/Contents/MacOS/KeyArc kvm return --json
```

```powershell
.\KeyArc.exe --cli kvm status --json
```

The two CLI entry points support status, devices, pair, enable, disable, return, switch and doctor. Wait for a successful exit before changing a monitor or audio input. During a Mac display reconfiguration, switch exits with code 7 and status reports topologyReady as false.

## Design and permissions

KeyArc runs in one app process. It uses macOS input authorization for the enabled features, with no Input Monitoring permission, background helper, or driver. Use **System Settings → Keyboard → Keyboard Shortcuts → Modifier Keys** to map Caps Lock to Control. The system handles that modifier directly for each keyboard, while app-side interception can require additional monitoring or lower-level input handling.

## Build and release

Use a Mac with the macOS 27 SDK and Python 3. For repeated local builds, you can use the same trusted code signing identity to keep the app signature stable across builds.

```sh
bash tests/run-tests.sh
./build.sh --signing-identity 'KeyArc Local'
bash package-dmg.sh --signing-identity 'KeyArc Local'
```

Replace `KeyArc Local` with the name or SHA-1 fingerprint of your existing identity. Local builds produce `build/KeyArc.app` and `build/KeyArc-<version>-dev-<branch>-<sha>-macOS27-<arch>.dmg`. For development, `./build.sh` also supports an ad hoc build. A rebuild with a different signing identity may require permission again.

Keep `VERSION` unchanged during development. Local builds default to `dev`. GitHub Actions test builds use `ci`. Both append `-dirty` after the short commit ID when the working tree has changes. In **Settings → About**, copy the channel, branch, full commit ID, UTC build time, working tree status and CI run ID (when available). These builds skip automatic updates. A manual check asks for confirmation and only looks up the latest release. Installing it can replace features under development.

Release packaging sets `KEYARC_CHANNEL=release` and keeps the filename `KeyArc-<version>-macOS27-<arch>.dmg`.

The [release workflow](.github/workflows/package-dmg.yml) reads the release version and build number from [VERSION](VERSION). A newer release version pushed to `main` triggers packaging, signature verification, and publication. A build-number-only change skips publishing. A manual run on `main` builds and verifies the artifact without publishing.

The GitHub Actions `release-signing` environment keeps the existing configuration names `KEYREMAP_SIGNING_P12` (Base64-encoded PKCS#12), `KEYREMAP_SIGNING_PASSWORD` (the PKCS#12 password), and `KEYREMAP_SIGNING_SHA1` (certificate fingerprint).

KeyArc is MIT-licensed. See the [license](LICENSE) and [third-party notices](THIRD-PARTY-NOTICES.txt) for the Hammerspoon 2 acknowledgment.

Windows release builds use x64 MSVC with the static WebView2 SDK loader. The release workflow packages both platforms before publishing. Configure the repository variable `KEYARC_WINDOWS_UPDATE_PUBKEY` with the raw 32-byte Ed25519 public key in hex and the `release-update-signing` environment secret `KEYARC_WINDOWS_UPDATE_SIGNING_KEY` with the matching private PEM encoded in Base64. Keep private signing material outside the repository. Windows builds also require Python 3. The ZIP name uses the channel and source information embedded in the executable. Release ZIPs keep the name `KeyArc-<version>-windows-x64.zip`.
