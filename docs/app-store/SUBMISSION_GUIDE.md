<!-- SPDX-License-Identifier: 0BSD -->
# App Store and TestFlight Submission Guide

From a fresh Apple Developer account to "Submit for Review". Do the steps in order. Each step has a check so you know it worked.

Related: [LISTING.md](LISTING.md) (all text fields and screenshots), [REVIEW_NOTES.md](REVIEW_NOTES.md) (paste into App Review), [../PRIVACY.md](../PRIVACY.md) (privacy policy), [../IOS-PIPELINE.md](../IOS-PIPELINE.md) (build details).

You need: a Mac with current Xcode, a paid Apple Developer Program membership, and an iPhone (a 16 Pro was the target) with iOS 17 or later.

## 1. Sign in to Xcode and create the App ID

1. Join the Apple Developer Program at developer.apple.com/programs if you have not.
2. In Xcode: **Settings → Accounts → +** → Apple ID. Select your team and check that it shows "Admin" or "Account Holder".
3. In the developer portal: **Certificates, Identifiers & Profiles → Identifiers → +** → **App IDs** → **App**.
   - Description: `Metal360`
   - Bundle ID, Explicit: `io.metal360.launcher`. This is the ID in the Xcode project today (`PRODUCT_BUNDLE_IDENTIFIER`). If you choose `io.metal360.app` instead, change it in `apps/launcher/ios/Metal360Launcher.xcodeproj` first and use it everywhere below. Do not mix them. The bundle ID cannot change after you create the app record.

Check: the identifier appears in the Identifiers list.

## 2. Enable the two capabilities on the App ID

Open the App ID and tick:

- **Extended Virtual Addressing** (`com.apple.developer.kernel.extended-virtual-addressing`)
- **Increased Memory Limit** (`com.apple.developer.kernel.increased-memory-limit`)

Save. Both must also be in the app's entitlements file (`templates/ios/Metal360.entitlements` holds the pair).

Check: re-open the App ID and both are ticked. With automatic signing, Xcode refreshes the provisioning profile on the next build.

## 3. Create the app record

1. App Store Connect → **Apps → + → New App**.
2. Platform iOS. Name `Metal360`. Primary language English (U.S.). Bundle ID from step 1. SKU any unique string, for example `metal360-ios`.
3. Fill the **App Information** and **Pricing** pages from [LISTING.md](LISTING.md).
4. **App Privacy**: answer "No, we do not collect data from this app". The label reads **Data Not Collected**. Enter the Privacy Policy URL from LISTING.md.

The privacy policy URL must open in a logged-out browser. It works once `docs/PRIVACY.md` is on `main` in the public repo.

## 4. Run the audit (must be 10/10 PASS)

From the repo root:

```sh
python3 tools/safety/scan.py --all
python3 tools/safety/appstore_audit.py
```

Both must exit 0, and the audit must report every check as PASS. Fix failures before going on. Do not skip a failing check; each one maps to an App Review rejection reason (missing privacy manifest, trademarks in UI text, bundled game modules or art, missing entitlements).

Later, after you build the archive, run the audit against the IPA too:

```sh
python3 tools/safety/appstore_audit.py --ipa path/to/Metal360.ipa
```

`tools/safety/appstore_audit.py` comes from the App Store readiness kit. If it is missing on your branch, merge that kit first.

## 5. Archive the App Store build

The App Store build is the **Universal Zero-JIT VM** flavour: one engine, about 10 MiB, no per-game `.dylib`, an empty library, shaders built on the device.

1. Open `apps/launcher/ios/Metal360Launcher.xcodeproj` in Xcode.
2. Select the `Metal360Launcher` scheme and **Any iOS Device (arm64)** as the destination.
3. In **Build Settings** for the Release configuration:
   - **Other Swift Flags**: add `-DMETAL360_APP_STORE`.
   - Engine side: build the engine runtime with `REX_APPSTORE_MODE` set. If your engine build does not yet read that setting, stop and ask; do not ship without it.
   - Signing: automatic, your team. Entitlements file: the one from step 2.
   - Check `MARKETING_VERSION` is `1.0.0` and `CURRENT_PROJECT_VERSION` is higher than any build already uploaded.
4. Pack the engine into the universal flavour with no game modules:

   ```sh
   python3 apps/launcher/scripts/pack_ios_game_ipa.py --universal-vm --app-store \
     --base-ipa ./out/Metal360Launcher.ipa --engine-dylib-dir <engine dylib dir>
   ```

   This writes `Metal360-AppStore-Universal.ipa`. Use `--help` for the exact flags. The packer refuses to add game modules in this mode.

   `--app-store` also wraps every engine dynamic library into a `.framework` bundle automatically (`Frameworks/lib<name>.dylib` becomes `Frameworks/<name>.framework/<name>` plus an `Info.plist`) and rewrites every install name and load command to match. App Store Connect rejects loose `.dylib` files (error `ITMS-90171`), so this step is what makes the upload pass. Builds without `--app-store` keep the plain `.dylib` layout for sideloading.
5. **One command (recommended):** `python3 tools/ios/archive_appstore.py` archives the app, wraps the engine libraries into `.framework` bundles, re-signs everything inside-out with the kernel entitlements, exports the `.ipa` and runs the audit. Add `--unsigned-dry-run` to try it before you have signed in to Xcode, `--method development` for a direct iPhone install, and `--upload` to send it to App Store Connect (needs `ASC_API_KEY_ID` and `ASC_API_ISSUER_ID`). A plain Product → Archive or `xcodebuild archive` does **not** embed the engine libraries, so it is not enough on its own. The manual route is:

   ```sh
   xcodebuild -project apps/launcher/ios/Metal360Launcher.xcodeproj -scheme Metal360Launcher \
     -configuration Release -destination 'generic/platform=iOS' \
     -archivePath ./out/Metal360.xcarchive archive OTHER_SWIFT_FLAGS='$(inherited) -DMETAL360_APP_STORE'
   ```

6. Re-run the audit on the result (step 4, `--ipa`).

Check: the archive's size is about 10 MiB, and `unzip -l` on the IPA shows no `.dylib` directly inside `Frameworks/` (only `*.framework` folders), no `libgame_*.dylib`, no `.m360`, no `SeedSupport` folder and no cover images.

## 6. Upload to TestFlight

Xcode Organizer:

1. **Window → Organizer → Archives**, select the archive, **Distribute App → App Store Connect → Upload**.
2. Accept automatic signing. Let it manage the profile.

Or from the shell:

```sh
xcodebuild -exportArchive -archivePath ./out/Metal360.xcarchive \
  -exportOptionsPlist ExportOptions.plist -exportPath ./out/export
xcrun altool --upload-app -f ./out/export/Metal360Launcher.ipa -t ios --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>
```

`ExportOptions.plist` needs `method` = `app-store-connect` (or `app-store`) and your `teamID`. Keep the API key out of the repo.

Then in App Store Connect → **TestFlight**:

1. Wait for processing (a few minutes to an hour). Fix any email about missing compliance, icon or plist keys.
2. Answer **Export Compliance** (standard encryption only; exempt).
3. Add yourself as an Internal Tester and install through the TestFlight app on a real iPhone 16 Pro.

## 7. Verify on the real device

On the TestFlight build:

- [ ] Launch: the library is empty and the app shows no trademarks.
- [ ] Import a clean-room test `.m360` through the Files picker. It appears and starts.
- [ ] No crash at launch (a crash means the entitlements are not in the profile; go back to step 2).
- [ ] MetalFX and Frame Generation toggles work. The FPS overlay shows.
- [ ] Touch layout editor saves a layout. A Bluetooth controller hides the touch controls.
- [ ] Quick Resume, Save Backup and TV Mode (AirPlay or HDMI) work.
- [ ] Settings → Diagnostics → Wi-Fi Local Diagnostics shows an address and PIN; sending a file from a Mac with `metal360 push` works, and the Local Network prompt appears.
- [ ] Airplane mode: the app still launches and plays.

## 8. Screenshots and submit

1. Capture the five clean-room screenshots described in [LISTING.md](LISTING.md#screenshot-plan): iPhone 6.9" (1320×2868), 6.5" (1284×2778) if needed, and iPad 13" (2064×2752). No commercial artwork anywhere.
2. In App Store Connect, open the version page for 1.0.0 and paste: Promotional Text, Description, Keywords, What's New, Support URL, Marketing URL and Copyright from LISTING.md.
3. **Build**: choose the build you tested.
4. **App Review Information**: no sign-in; paste [REVIEW_NOTES.md](REVIEW_NOTES.md); attach the clean-room test archive.
5. **Age Rating**: fill the questionnaire; expect 4+.
6. **Version Release**: manual release is safest for a first version.
7. **Add for Review → Submit for Review.**

Check: status moves to **Waiting for Review**. Reviews usually finish in one or two days.

## If review rejects it

- **4.7 (software not included in the app)**: reply with the notes in REVIEW_NOTES.md and point to the clean-room test attachment. Do not add a game catalog or download source to the app.
- **2.5.2 (downloaded code)**: show the audit result and that the build has no `MAP_JIT` or `dlopen` of imported content.
- **5.2 (intellectual property)**: grep your listing and screenshots for any trademark or commercial title and remove it. Re-run `tools/safety/scan.py --all`.
- **Entitlement or memory crashes**: step 2 and a fresh provisioning profile.
