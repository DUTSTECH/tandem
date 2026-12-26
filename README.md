# Tandem

Copies files and text between one Mac and one Android phone, directly and encrypted.
The Mac app is version 1.4 and the phone app is version 1.2. They work together.

## Set up

1. **Mac:** open Tandem from Applications. Allow Bluetooth, local network and notifications.
2. **Bitdefender:** when it asks about `/Applications/Tandem.app/Contents/MacOS/Tandem`, choose Allow. Tandem needs this to save to Downloads.
3. **Phone:** copy `dist/Tandem-1.2.apk` to the phone, open it in Files, and allow installs from that app when asked. Afterwards, turn that permission off again.
4. **Pair:** choose Show code on the Mac, scan it with Tandem on the phone, and check that the six digits match.
5. **Phone battery:** in Tandem, follow Stay connected. On ColorOS, also allow auto-launch and background activity for Tandem.

To stop the Mac asking about copied text, open System Settings > Privacy & Security > Paste from Other Apps and allow Tandem.

## Use

| | |
|---|---|
| Mac text to phone | Copy it. It arrives by itself. |
| Phone text to Mac | Select it and choose Copy to Mac, or copy it and tap Send clipboard in the notification or the Quick Settings tile. |
| Mac files to phone | Click the menu bar icon and drop them on the box, drop them on the icon itself, or right-click > Services > Send to Phone with Tandem. |
| Phone files to Mac | Share > Send to Mac. |

Files arrive in Downloads on the Mac and Downloads/Tandem on the phone. Files over 2 MB need Wi-Fi.

## If it does not connect

1. Open Tandem on the phone. It tries again straight away, and shows the exact problem for Wi-Fi and Bluetooth.
2. **Wi-Fi:** the Mac needs Tandem 1.3 or later. In earlier versions macOS refused every Wi-Fi connection from the phone. A VPN, ad blocker or security app on the phone can also stop Tandem from reaching the Mac. Let Tandem bypass it, or turn it off to test.
3. **Bluetooth:** if the Mac says it has no free Bluetooth channels, restart the Mac.
4. On ColorOS, allow auto-launch and background activity for Tandem, or the phone may close it.
5. If the Mac's firewall is on, Tandem should be set to Allow in System Settings > Network > Firewall > Options.

## Build

`mac/build-app.sh` builds `dist/Tandem.app`. In `android`, `gradle :app:assembleRelease` builds the phone app.
Keep `android/release.keystore` and `android/keystore.properties` private and backed up: phone updates must be signed with the same key.
After an update, macOS and Bitdefender ask again, because the app has changed.

See DESIGN.md for the protocol and what is and is not protected.
