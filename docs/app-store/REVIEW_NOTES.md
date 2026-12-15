<!-- SPDX-License-Identifier: 0BSD -->
# App Review Notes

Paste everything inside the block below into **App Store Connect → App Review Information → Notes**. Before submitting, attach the clean-room test archive named in the block (see the checklist under it).

```
Metal360 is a player for retro console game archives. It ships with an EMPTY library. It contains no games, ROMs, BIOS files, cover art or other copyrighted software (Guideline 4.7). Users supply their own legally backed-up ".m360" archives, which Metal360 imports through the standard iOS file picker.

GUIDELINE 4.7 - NO BUNDLED OR DOWNLOADED SOFTWARE STORE
- The app has no catalog, no store, no built-in download source and no in-app purchases. Its default library is empty.
- Archives come only from the user's own files (Files app, AirDrop, iCloud Drive), from the user's own Mac over Wi-Fi, or from a web address the user types in.
- All UI text is generic. The app uses no third-party trademarks.

GUIDELINE 2.5.2 - NO DOWNLOADED OR RUNTIME-GENERATED NATIVE CODE
- Metal360 is an interpreter. It runs the imported archive on a threaded virtual machine that is part of the signed app binary.
- It does NOT use JIT: no MAP_JIT, no pthread_jit_write_protect_np, no writable-and-executable memory, no dynamic code generation.
- It does NOT load code at runtime: the App Store build links the engine into the app bundle and contains no per-game dynamic libraries. No dlopen of anything downloaded or imported. Imported archives are treated as data.
- The App Store build is the "Universal Zero-JIT VM" flavour (compile flag METAL360_APP_STORE). It adds no executables to the bundle after signing.

ENTITLEMENTS
- com.apple.developer.kernel.extended-virtual-addressing and com.apple.developer.kernel.increased-memory-limit.
- Why: the guest machine uses a 32-bit address space that must be mapped as one contiguous block. Without JIT, that address space is mapped directly, so the app needs a large virtual address reservation and a higher memory limit. Without them the app is terminated for memory use on larger archives.
- Both are standard capabilities, enabled on the App ID in the developer portal.

LOCAL NETWORK PERMISSION (NSLocalNetworkUsageDescription, Bonjour service _metal360link._udp)
- Used only for features the user starts: (1) optional Wi-Fi transfer of an archive from the user's own Mac, behind a PIN, (2) optional System Link local multiplayer between nearby devices, (3) downloading an archive from a web address the user enters.
- Declining the permission does not affect the rest of the app.

PRIVACY
- Data Not Collected. No analytics, no tracking, no ads, no third-party SDKs, no accounts. PrivacyInfo.xcprivacy is included. Privacy policy: https://github.com/ryancircelli/metal360/blob/main/docs/PRIVACY.md

HOW TO TEST (no sign-in needed)
1. Launch the app. The Library is empty. Tap Import.
2. Import the attached test archive "metal360-cleanroom-test.m360". It was built from a small test program that we wrote and release under the 0BSD license. It contains no third-party content. It appears in the Library and starts when tapped, showing a plain test pattern.
3. Settings: open the app Settings and a game's settings. Try MetalFX upscaling, 2x Frame Generation, render scale and the FPS overlay.
4. Touch Layout Editor: start the test title, tap the layout button, drag controls to new positions, save the layout. Connect a Bluetooth controller (if you have one) and the touch controls hide.
5. Save Backup: open the game's detail screen, tap Save Backup to export a zip of the saves, and Restore to load it back.
6. Quick Resume: leave the test title, relaunch the app, and resume it.
7. Local Network: Settings > Diagnostics > Wi-Fi Local Diagnostics shows an address and PIN. Accept the Local Network prompt to see it work; deny it and everything else keeps working. Transfer from a Mac uses our command-line tool (metal360 push), which needs the user's own Mac and archive, so it cannot be exercised on the review device alone.
8. TV Mode: connect an AirPlay or HDMI display to see TV Mode switch the game to it.

CONTENT
We do not distribute games. If the review team imports an archive of its own, that is the same flow a user follows. Archives are the user's responsibility and Metal360 does not fetch any.

Contact: https://github.com/ryancircelli/metal360/issues
```

## Before you paste this

- [ ] Build the clean-room test archive from the repo's own test program (the one the boot gate uses) and attach it as `metal360-cleanroom-test.m360` under **App Review Information → Attachment**. Re-read the notes: step 2 promises this file.
- [ ] Confirm the archive contains no commercial assets, then run `python3 tools/safety/scan.py --all`.
- [ ] Check each claim against the build you upload: the App Store build holds no `.dylib` except frameworks inside the bundle's `Frameworks/`, and `appstore_audit.py --ipa` passes.
- [ ] Check the Diagnostics path in step 7 and the Save Backup, Quick Resume and TV Mode wording against the UI in the build you upload. Edit the steps if a label differs.
- [ ] If the reviewer rejects with 4.7 anyway, the usual reply is: the app is an interpreter, ships no content, and the review attachment was built from our own test program.
