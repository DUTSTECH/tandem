# Tandem: design and threat model

Tandem links one Mac and one Android phone. It sends files and copied text directly between them, with no server.

## Links

| | Wi-Fi link | Bluetooth link |
|---|---|---|
| Transport | TCP, found with Bonjour | Bluetooth LE L2CAP channel |
| Mac's role | Listens | Advertises and listens |
| Phone's role | Connects out (no open ports) | Scans and connects out |
| Carries | Everything | Text; files up to 2 MB when Wi-Fi is down |

The Mac listens with plain sockets, not Apple's NWListener. macOS refused every connection from another device when the
sandboxed app used NWListener, although connections from the Mac itself worked.

Both links stay up together. Copied text up to 64 KB goes over both, and the receiver drops the
second copy by its sequence number. Longer text uses Wi-Fi if it is up, otherwise Bluetooth.

Bluetooth's own pairing and encryption are not used or trusted. Both links run the same secure channel.

## Secure channel (version 1)

There is one fixed cipher suite and no negotiation, so there is nothing to downgrade.

- Key exchange: ML-KEM-1024 and X25519 together. An attacker has to break both.
- Authentication: a 256-bit key shared only by the two devices. Symmetric keys of this size are not
  practically threatened by quantum computers, so no signature scheme is needed.
- Encryption: AES-256-GCM, with a separate key and record counter for each direction.
- Hash and key derivation: SHA-256, HMAC and HKDF.

`I` is the phone and `R` is the Mac. `PSK` is the link key, or the QR secret while pairing.
`H` is SHA-256. All fields have a fixed length.

    msg1  I->R  mode(1) nI(32) commit(32) xI(32) ekI(1568) mac1(32)            1697 bytes
    msg2  R->I  nR(32) xR(32) ct(1568) mac2(32)                                1664 bytes
    msg3  I->R  reveal(32) mac3(32)                                              64 bytes

    commit = H(reveal)
    k1     = HKDF(ikm=PSK, salt="", info="tandem1 hello" || mode)
    mac1   = HMAC(k1, msg1 without mac1)
    th     = H("tandem1" || msg1 || msg2 without mac2)
    prk    = HKDF-Extract(salt=PSK, ikm = mlkem_ss || x25519_ss)
    key(L) = HKDF-Expand(prk, "tandem1 " || L || th, 32)
    mac2   = HMAC(key("confirm r"), th)
    mac3   = HMAC(key("confirm i"), th || reveal)
    phone to Mac key = key("i2r"), Mac to phone key = key("r2i")

The Mac checks `mac1` before any other work and closes silently if it is wrong. Someone without the
key gets no reply, and reaches only a fixed-size read and one HMAC.

### Records

    length(4, big endian) || AES-256-GCM(key, nonce = 0(4) || counter(8), aad = length, plaintext)

`length` covers ciphertext and tag, and is at most 65536 + 16. The counter starts at 0 and goes up by one per
record. A changed, replayed, reordered or dropped record fails to decrypt, which closes the link.

### Pairing

1. The Mac shows a QR code with a new random 256-bit secret. It works once and expires after 2 minutes.
2. The phone scans it and runs the handshake with mode 1 and the secret as `PSK`.
3. Both show six digits: `key("sas" || reveal)` as a number, mod 1,000,000.
4. The user checks that the digits match and clicks Pair on the Mac.
5. Both save `key("link" || reveal)` as the new link key. The QR secret is discarded.

The digits protect against someone who photographed the QR code. `commit` fixes the phone's `reveal` before
it sees the Mac's half, so an attacker gets one guess in a million, not an offline search.

## Messages

Each record's plaintext is `type(1) || body`. Integers are big endian.

| Type | Name | Body |
|---|---|---|
| 1 | HELLO | device name, UTF-8, up to 64 bytes |
| 2 | PING | empty |
| 3 | PONG | empty |
| 4 | CLIP | seq(8) flags(1) text chunk; flag 1 = last chunk; 1 MB total |
| 5 | FILE_OFFER | id(8) size(8) name, UTF-8, up to 1024 bytes |
| 6 | FILE_ACCEPT | id(8) |
| 7 | FILE_DATA | id(8) offset(8) bytes |
| 8 | FILE_END | id(8) |
| 9 | FILE_DONE | id(8), receiver has saved the file |
| 10 | FILE_CANCEL | id(8) reason(1) |
| 11 | PAIR_OK | empty, Mac to phone, pairing only |
| 12 | UNPAIR | empty |

An unknown type or malformed body closes the link.

## Threat model

| Threat | Defence |
|---|---|
| Someone on the same network, or in Bluetooth range, listens | Every byte after the handshake is encrypted |
| Traffic is recorded now and decrypted later with a quantum computer | ML-KEM-1024, with new keys for every connection |
| A link key is stolen later, and old recordings are attacked | Forward secrecy: old session keys never depended on the link key alone |
| Someone impersonates either device | Needs the link key; both sides prove they have it |
| Tampering, replay, reordering, cutting off a transfer | Authenticated counters, exact offsets, exact final size |
| Port scans and unpaired devices | No reply without the key; the phone does not listen at all |
| Someone photographs the QR code | One use, 2 minutes, six-digit check, click on the Mac |
| Tracking the Mac by Tandem's Bluetooth identifier | It is derived from the link key and changes daily |
| Traffic leaving the local network | The Mac accepts, and the phone tries, only local addresses; never by mobile data or through a VPN's tunnel |
| Harmful file names (`../`, hidden files, overwrites) | Names are cleaned, and existing files are never replaced |
| Harmful file contents | Never opened automatically; macOS quarantine mark is kept |
| A bug in the Mac app is exploited | App Sandbox: only Downloads, chosen files, network, Bluetooth |
| Another Android app makes Tandem send its own private files | `file:` links and Tandem's own provider are refused |
| Passwords copied on the Mac | Items marked concealed or transient are never sent |

### Not covered

- A device that is already compromised, or unlocked in someone else's hands.
- Jamming of Wi-Fi or Bluetooth, and traffic analysis of when and roughly how much is sent.
- Passwords copied from apps that do not mark them as private.
- People on your Wi-Fi can see that this Mac runs Tandem, and its network name, which macOS announces anyway.
- Another app that is open on the phone can ask Tandem to send text or a file it already has. The Mac shows a
  notification when text arrives, and never opens files by itself.
- Someone flooding the Mac with connections could delay reconnecting. They still could not get in.
- Undiscovered bugs. This is tested but has had no independent audit.

## How it is tested

- `run-tests.sh`: the Kotlin phone code against the real Mac code, including tampering, replay, impersonation, hostile
  file names and malformed messages. The `-bt` suites use the Mac's Bluetooth stream code over a local socket.
- `tandem-peer wifi-listener`, `wifi-announce` and `channel-slot`: the Mac's listener, Bonjour name and Bluetooth channel rules.
- `e2e.py`: the Android app in an Android 17 emulator against the sandboxed Mac app.
- `drop_test.py`: the box under the menu bar icon, and dropping files on it.
- `mac/test-installer.sh`: real installs, updates and uninstalls, with a separate test app.
- `vpn_test.py`: the Android app while another app runs a VPN.
- `release_test.py`: the release build, paired by scanning the Mac's QR code with the emulator's camera.

Test copies keep their throwaway key in a file, so no test touches the Mac's keychain. That leaves the real keychain code in
`KeyStore.swift` without an automatic test. After changing it, pair, update and unpair by hand.

Test hooks exist only in `build-app.sh test` and in Android debug builds, never in the installed apps.

These all connect from the Mac itself. macOS treats connections from another device differently, so Wi-Fi changes also need a
test with a real phone: check `/usr/bin/log show --predicate 'process == "Tandem"'` for `Operation not permitted`.

## Releases

- The Mac app is signed with a self-made certificate whose only name is "Tandem", the same one each time. The phone app has its own
  key, and phones refuse an update signed with any other. Both keys stay on the developer's Mac, and never go to GitHub.
- Apple has not checked the Mac app, and the installer itself is not signed. A download is as safe as the GitHub account it comes
  from. `update.sh` also checks the app's signature before it installs.
- Mac updates run as the user, never as an administrator. The installer waits for Tandem to quit and never forces it: closing an app
  while macOS asks about its key can crash the keychain service and lock the keychain.
- `check-private.py` keeps names, email addresses and home folder paths out of the project, its history and the built files.
