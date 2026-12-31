# Tandem

Copies files and text between one Mac and one Android phone, directly and encrypted.
Both apps get the same version number, and different versions work together.

## Set up

Everything is on the [Releases page](https://github.com/DUTSTECH/tandem/releases/latest).

1. **Mac:** open `Tandem-Mac-Installer`. The first time, macOS blocks it, because it is not from a registered Apple developer. Open System Settings > Privacy & Security, scroll down and choose Open Anyway. It does not need an administrator. Then allow Bluetooth, local network and notifications for Tandem.
2. **Bitdefender:** when it asks about `/Applications/Tandem.app/Contents/MacOS/Tandem`, choose Allow. Tandem needs this to save to Downloads.
3. **Phone:** open `Tandem-Android` on the phone, and allow installs from that app when asked. Afterwards, turn that permission off again.
4. **Pair:** choose Show code on the Mac, scan it with Tandem on the phone, and check that the six digits match.
5. **Phone battery:** in Tandem, follow Stay connected. On ColorOS, also allow auto-launch and background activity for Tandem.

To stop the Mac asking about copied text, open System Settings > Privacy & Security > Paste from Other Apps and allow Tandem.

## Use

| | |
|---|---|
| Mac text to phone | Copy it. It arrives by itself. |
| Phone text to Mac | Select it and choose Copy to Mac, or copy it and tap Send clipboard in the notification or the Quick Settings tile. |
| Mac files to phone | Click the menu bar icon and drop them on the box, drop them on the icon itself, or right-click > Services > Send to Phone with Tandem. |
| Phone photos to Mac | Send photos in Tandem or its notification, or Share > Send to Mac. |
| Other phone files to Mac | Send files in Tandem or its notification, or Share > Send to Mac. |

Files arrive in Downloads on the Mac and Downloads/Tandem on the phone. Files over 2 MB need Wi-Fi.

## If it does not connect

1. Open Tandem on the phone. It tries again straight away, and shows the exact problem for Wi-Fi and Bluetooth.
2. **Wi-Fi:** the Mac needs Tandem 1.3 or later. In earlier versions macOS refused every Wi-Fi connection from the phone. A VPN, ad blocker or security app on the phone can also stop Tandem from reaching the Mac. Let Tandem bypass it, or turn it off to test.
3. **Bluetooth:** if the Mac says it has no free Bluetooth channels, restart the Mac.
4. On ColorOS, allow auto-launch and background activity for Tandem, or the phone may close it.
5. If the Mac's firewall is on, Tandem should be set to Allow in System Settings > Network > Firewall > Options.

## Update

Install the new version over the old one, on either device. Pairing and settings are kept. The two apps can be updated separately.

On a Mac with this project and the GitHub tool `gh`, `./update.sh` does it in one step, without the Open Anyway step, and fetches the phone app.

After an update, macOS asks once before the new version may use the pairing key. Choose Always Allow. Only an Apple developer certificate avoids this, and that would put a person's name and email address in every copy. Bitdefender may ask again too.

## Uninstall

**Mac:** open `Tandem-Mac-Uninstaller` and click through it. It removes the app, its pairing key, settings, permissions and login item. Received files stay in Downloads. macOS keeps a small, empty folder for every app that has run.
**Phone:** remove it like any other app.

## Release

Every commit on main publishes a new release of both apps by itself, in about half a minute. Turn this on once in a new copy of the project with `git config core.hooksPath .githooks`.

`release.sh` does the work: it builds both apps, runs the quick tests, checks signatures, versions and permissions, and stops if it finds a key, a password or anything personal in the project, its history or the built files. Then it pushes and publishes.

- Try it without publishing: `./release.sh --dry-run`
- Commit without a release: `TANDEM_NO_RELEASE=1 git commit ...`
- If it stopped, fix the problem and run `./release.sh`.

Keep these private and backed up. They are not in git:

- `android/release.keystore` and `android/keystore.properties`. Phones only accept updates signed with this key.
- `mac/signing.keychain-db` and `mac/signing.password`. Without them, `mac/make-signing.sh` makes new ones, and macOS asks for Tandem's permissions again.

See DESIGN.md for the protocol and what is and is not protected.
