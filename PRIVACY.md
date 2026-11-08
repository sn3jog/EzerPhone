# EzerPhone Privacy Policy

Last updated: 8 November 2026

EzerPhone is a SIP softphone. It connects to the telephony servers that you set up
yourself and, for accounts that use it, to the EzerPhone push gateway described below.

## What the developer collects

Nothing beyond what the push gateway needs to wake the app. The app has no analytics,
no advertising, no tracking and no crash reporting.

## What stays on your iPhone

- **SIP accounts.** Server addresses, user names and settings are kept in the app's
  storage; passwords and tokens are kept in the iOS Keychain. They are sent only to
  the SIP server of that account, to sign in.
- **Contacts.** If you allow access, names and phone numbers are read from the iOS
  Contacts app and shown in EzerPhone so you can call them. They are not uploaded
  anywhere.
- **Call history and favourites** are kept in the app's storage on the device.
- **Microphone.** Audio is captured only during a call and is sent to the other
  party through your SIP server, as in any phone call.

## What goes to the servers you choose

- Calls and registration go to the SIP server of the account you set up. That
  server, and your telephony provider, see your account name, IP address, the
  numbers you call and the call audio. Their own privacy policies apply.
- If you turn on "knock" for an account, the app calls the HTTPS address you entered
  before signing in, so that server learns your current IP address.
- **Push gateway.** iOS stops the app's connection in the background, so for accounts set
  up from a link of a PBX that supports it, the app registers this iPhone's push token with
  the EzerPhone push gateway and gets back an identifier and a secret. The gateway stores
  only the push token, its environment, that random identifier and the time of the last
  update. It does not know account numbers or passwords, uses the data only to deliver
  incoming-call notifications, and shares the token only with Apple to deliver the push.
  A record is deleted when you sign out of the account, when Apple reports the token
  invalid, or after 90 days without an update. The app gives the identifier and secret,
  with the account's number and password, to that PBX's own server. When a call arrives,
  the PBX asks the gateway to wake the app, and the push sent through Apple carries the
  number called and the caller's number. The PBX never sees the push token.
- If you open a one-tap setup link (`ezerphone://setup?t=…`), its one-time code is
  sent to the setup service named in the app to fetch the account settings.

## Deleting your data

Deleting an account in Settings removes its settings and secrets from the device.
Deleting the app removes its storage; iOS may keep Keychain entries after that, so
delete the accounts in Settings first to remove their passwords as well.

## Children

EzerPhone is not directed at children and collects no data from anyone.

## Changes and contact

Changes to this policy are published in this file. Questions can be asked through
the issue tracker of the EzerPhone repository; questions about the push gateway go to
support@sip.ezer.info.
