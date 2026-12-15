<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 Privacy Policy

**Effective date: December 15, 2026** · Applies to Metal360 for iPhone and iPad, version 1.0.0 and later.

**Short version:** Metal360 does not collect, store on a server, sell or share any personal data. It has no analytics, no tracking, no ads and no third-party SDKs. Everything you import or create stays on your device.

## What Metal360 collects

Nothing. Specifically:

- **No personal data.** No name, email, contact, location, identifier, usage data, diagnostics or purchase data is collected by the developer.
- **No analytics or crash reporting.** The app contains no analytics or crash-reporting code.
- **No tracking.** The app does not track you across other companies' apps or websites, and does not use the advertising identifier. The privacy manifest (`PrivacyInfo.xcprivacy`) declares tracking as off and lists no collected data types.
- **No ads.**
- **No third-party SDKs** that collect data.
- **No accounts.** There is nothing to sign up for.

In the App Store privacy label this is **Data Not Collected**.

## What stays on your device

These items are created and kept only on your device, in the app's own storage:

- Game archives (`.m360` files) you import
- Game saves, save states and Quick Resume snapshots
- Compiled shader caches
- Settings, touch-layout presets, controller choices and your optional gamertag
- Save backups you create (a zip file you choose where to store or share)
- Log files, which are shared only if you tap the share button yourself

Deleting the app deletes this data.

## Permissions the app asks for

**Files access.** When you import a `.m360` file, iOS shows its own file picker. Metal360 can read only the files you pick. It does not browse your other files.

**Local Network.** iOS asks for this permission the first time the app uses your local network. Metal360 uses it only for features you start yourself:

- **Wi-Fi transfer from your own Mac.** If you turn on Wi-Fi Local Diagnostics in Settings, the app shows an address and a PIN, and your Mac on the same network can send a `.m360` file to the app. The PIN is required, and the server runs only while you leave it on.
- **System Link play.** The app discovers other Metal360 devices on your Wi-Fi so you can play local multiplayer with friends.
- **Download from URL.** If you type a web address for a `.m360` file you own, the app downloads it from that address.

If you decline the permission, the rest of the app works normally.

**Game controllers.** Bluetooth and wired controllers are read through Apple's Game Controller framework. Controller input is processed on the device and is not sent anywhere.

**Motion sensors (optional).** If you enable gyro aiming, motion data is read on the device to move the aim. It is not stored or sent.

## Network use you control

- **Online relay (optional, off by default).** If you enter your own relay server address for online System Link, the app connects to that server. What that server sees is up to whoever runs it: typically your IP address, your gamertag and a room code. The developer of Metal360 does not run a relay and receives none of this. The default relay address is empty.
- **Download from URL.** The server hosting that file sees your request, as with any download.
- **AirPlay and HDMI.** TV Mode sends video and audio to a display you choose, through Apple's system features.

Metal360 does not contact any server by itself.

## Children

Metal360 does not collect data from anyone, including children. The app ships with no games or content. What you play depends on the archives you supply.

## Content you supply

Metal360 contains no games, ROMs, BIOS files or other copyrighted software. You must supply your own legally backed-up `.m360` archives. Whatever those archives contain is between you and the rights holder. Metal360 does not read their contents for any purpose other than running them on your device.

## Changes to this policy

If this policy changes, the new version will be posted at this address with a new effective date. Metal360 will not begin collecting data without a clear change to this policy and to its App Store privacy label.

## Contact and support

Questions or requests: open an issue at <https://github.com/ryancircelli/metal360/issues>.
