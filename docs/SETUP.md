# Setup & permissions

## 1. Build and run

```bash
cd Skydeck
swift test
scripts/setup_signing.sh         # once: creates a stable local signing identity
scripts/package_app.sh release   # → dist/Skydeck.app (signed with it)
open dist/Skydeck.app
```

Skydeck is a menu-bar app (`LSUIElement`), so it has no Dock icon. Use the
sparkles item in the menu bar, or press `⌃Space`, to open the command bar.
Press `⌥Space` (or click the mic once) for hands-free voice mode: speak a
command, pause, and it is submitted; keep talking to steer or chain commands.

To work in Xcode: `open Package.swift` and run the `Skydeck` scheme.

## 2. Info.plist keys (already in `Resources/Info.plist`)

| Key | Value | Why |
|---|---|---|
| `LSUIElement` | `true` | Menu-bar-only app, no Dock icon |
| `CFBundleIdentifier` | `com.abxox.Skydeck` | Stable TCC identity |
| `LSMinimumSystemVersion` | `26.0` | Targets macOS 26+ |
| `NSPrincipalClass` | `NSApplication` | AppKit lifecycle |
| `NSHighResolutionCapable` | `true` | Retina rendering |
| `NSMicrophoneUsageDescription` | text | Required for dictation |
| `NSSpeechRecognitionUsageDescription` | text | Required for on-device speech |

There is **no** usage-description key for Screen Recording or Accessibility:
macOS gates those through TCC prompts triggered by the API call itself.

## 3. Entitlements (`Resources/Skydeck.entitlements`)

| Entitlement | Value | Why |
|---|---|---|
| `com.apple.security.app-sandbox` | `false` | A sandbox blocks AX control of other apps, global hotkeys and screen capture. Distribute outside the App Store. |
| `com.apple.security.network.client` | `true` | Calls the OpenRouter API |
| `com.apple.security.device.audio-input` | `true` | Microphone for dictation |

## 4. macOS permissions (TCC)

Grant these once in **System Settings → Privacy & Security**:

| Permission | Pane | When prompted | Needed for |
|---|---|---|---|
| Screen & System Audio Recording | `Privacy_ScreenCapture` | First screen capture | Seeing your screen |
| Accessibility | `Privacy_Accessibility` | First AX read / CGEvent | AX map, clicks, typing, hotkeys monitoring |
| Microphone | `Privacy_Microphone` | First dictation | Push-to-talk |
| Speech Recognition | `Privacy_SpeechRecognition` | First dictation | On-device transcription |

Skydeck's **Settings → Permissions** tab (and the command bar's “Finish setup”
card) shows live status and deep-links each pane
(`x-apple.systempreferences:com.apple.preference.security?Privacy_*`).

Grant each permission **once**. With the stable local signing identity the
grants are tied to the certificate, not to one binary, so they survive future
rebuilds (verify with `--doctor` before and after a rebuild). The local
certificate must be trusted for code signing (see §6); without that, macOS
cannot match the grant to the app and keeps reporting the permission as
missing.

After granting, macOS may require quitting and relaunching Skydeck.

Skydeck never touches the login Keychain, so no keychain password prompt can
appear at launch or on rebuild.

### `⌃Space` conflict

macOS binds `⌃Space` to "Select the previous input source" by default. If the
command bar does not open, disable that shortcut in
**System Settings → Keyboard → Keyboard Shortcuts → Input Sources**.

## 5. API key

1. Create a key at <https://openrouter.ai/keys>.
2. Paste the key into the command bar's setup card, or Skydeck → Settings →
   Models → **Save**. You only need to do this once.
   It is stored in `~/Library/Application Support/Skydeck/credentials.json`
   (folder `0700`, file `0600`, excluded from backups), never in UserDefaults
   and never in the Keychain.
3. Pick a preset (or Custom + your own base URL/model ID).
4. The usage bar reads the authoritative free-tier counter from
   `GET https://openrouter.ai/api/v1/key`; local request counting continues if
   that call fails.

## 6. Signing notes

- `scripts/setup_signing.sh` creates a self-signed *Skydeck Local Signing*
  certificate in `~/Library/Keychains/skydeck-signing.keychain-db`, trusts it
  for code signing in the user's trust settings, and `package_app.sh` signs
  with it. Every build then satisfies the same designated requirement
  (`identifier "com.abxox.Skydeck" and certificate leaf = H"814c…"`), which is
  what TCC stores when you toggle a permission on — so grants persist across
  rebuilds.
- Why trust matters: TCC validates the app's signature against the stored
  requirement. An untrusted self-signed certificate fails that check even when
  `codesign --verify` passes, and macOS then reports Screen Recording and
  Accessibility as missing no matter how often the switches are turned on.
- An ad-hoc signed build (`codesign --sign -`) gets a cdhash-only requirement
  that changes on every rebuild, which is why permissions used to reset.
- For distribution, use a Developer ID Application identity, notarize with
  `notarytool`, and staple the ticket.

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
| Black/empty screenshots | Screen Recording permission missing; relaunch after granting |
| "Element e3 is no longer on screen" | The AX tree changed between observation and action; the next loop has a fresh map |
| Clicks do nothing | Accessibility permission missing for both Skydeck and the target app |
| Dictation does nothing | Check Microphone + Speech Recognition; on-device recognition must support your locale |
| `401` in the command bar | API key invalid or cleared; re-save it in Settings |
| `429` | Free-tier limit; wait for the retry window or switch models |
| `402` | Out of OpenRouter credits |
| Hotkey does nothing | Input-source shortcut conflict, or another app owns `⌃Space` / `⌥Space` |
| Voice stops after a few tries | Check Microphone + Speech Recognition; on-device recognition must support your locale |
