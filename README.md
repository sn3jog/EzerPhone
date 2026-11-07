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
2. **Server.** `sipphone/Services/SecretsConfig.swift` holds a placeholder `serverBase`. It is
   the URL of the helper service that sits next to your PBX and offers `provision.php`
   (one-tap setup), `knock.php` (IP allow-listing before registration) and `logupload.php`
   (debug logs). Leave the log token empty to disable log upload. Without such a service the
   app still works: enter your SIP account by hand in Settings.
3. **Dependencies** come through Swift Package Manager (`linphone-sdk-swift-ios`) and resolve
   when the project is opened.

## Privacy

The app collects nothing for its developer: see [PRIVACY.md](PRIVACY.md).

## Notes

- iOS drops the SIP connection when the app goes to the background. To ring anyway, an account
  can name a push gateway (Settings → the account → Incoming in the background), which wakes the
  app with a VoIP push when its PBX asks it to. Sending those pushes takes the publisher's APNs
  key, so a build under another team needs its own key and gateway.
- The interface is built from its own small design system, `Views/InkStyle.swift` and
  `Views/InkGlyphs.swift`.
- `ezerphone://setup?t=<token>` is the URL scheme used for one-tap setup.

## License

EzerPhone is free software under the [GNU General Public License v3.0](LICENSE). It is built on
[liblinphone](https://www.linphone.org) by Belledonne Communications, which is also GPLv3.
