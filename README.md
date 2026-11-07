<p align="center"><img src="assets/logo.png" alt="EzerPhone" width="260"></p>

# EzerPhone

A hand-drawn SIP softphone for iPhone: sepia ink on parchment, built with SwiftUI on the
Linphone SDK and CallKit. Several accounts, per-account SRTP, an in-call keypad for voice
menus, and one-tap account setup from a link. Available in Russian, English, German,
Spanish, Hebrew, Arabic, Latvian, Lithuanian, Estonian, Chinese (Simplified), Korean and
Japanese, switchable in Settings.

Requires iOS 15 or later.

## Before you build

1. **Signing.** The project is set up for the App Store build (`info.ezer.sipphone`). To build
   your own copy, open `sipphone.xcodeproj`, select the `sipphone` target, pick your own team
   under Signing & Capabilities and change the bundle identifier to one of your own.
2. **Server.** The app is not tied to any PBX and ships with no server address. Enter a SIP
   account by hand in Settings, or use a setup link from your PBX: `ezerphone://setup?t=<token>&s=https://host:port`
   or the page address `https://host:port/i/<token>` (paste it with "Paste setup link" in Settings).
   The helper service behind such links offers `provision.php` (one-tap setup), `knock.php`
   (IP allow-listing before registration) and `push.php` (VoIP push). A server named by a link is
   shown to the user and must be confirmed. `SecretsConfig.swift` can optionally name a server for
   debug log upload; leave it empty otherwise.
3. **Dependencies** come through Swift Package Manager (`linphone-sdk-swift-ios`) and resolve
   when the project is opened.

## Incoming calls in the background (VoIP push)

Without a push, iOS drops the SIP connection when the app goes to the background and incoming calls are lost. The app supports PushKit VoIP push. Only the publisher of an app can send it a push (one APNs key), so a small **push gateway** (`gateway/`, with its own README) holds that key for every PBX:

1. **Publisher:** enable **Push Notifications** for the App ID (Xcode does this itself with automatic signing; the Release configuration signs with `sipphone.entitlements`), create an **APNs key** (`.p8`), run the gateway behind HTTPS, and put its URL into `SecretsConfig.pushGateway` before building.
2. **App:** registers its device token at the gateway and hands only the gateway's `id` and `secret` to each PBX (`POST <pbx>/push.php`), together with the SIP account. The PBX never sees the token.
3. **PBX:** stores them, and on a call to that number asks the gateway for a push (`POST /v1/wake`), then holds the call until the phone has registered again. That part is not in this repository; the contract is in `gateway/README.md`.
4. Debug builds carry no push entitlement (a free Personal Team can't have it) and use the sandbox environment if you add it yourself.

## Privacy

The app collects nothing for its developer: see [PRIVACY.md](PRIVACY.md).

## Notes

- Push notifications for incoming calls need a paid Apple developer account (PushKit). Without
  it, iOS drops the SIP registration when the app goes to the background.
- The interface is built from its own small design system, `Views/InkStyle.swift` and
  `Views/InkGlyphs.swift`.
- `ezerphone://setup?t=<token>` is the URL scheme used for one-tap setup.

## License

EzerPhone is free software under the [GNU General Public License v3.0](LICENSE). It is built on
[liblinphone](https://www.linphone.org) by Belledonne Communications, which is also GPLv3.
