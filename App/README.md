# App bundle resources

Files in this folder are used by `Packaging/build-app.sh` (or an Xcode app target) to turn the SwiftPM
executable `VibeChargeApp` into `VibeCharge.app`. Nothing here contains real identities (PID §14).

| File | Purpose |
|---|---|
| `Info.plist` | `LSUIElement` (menu bar app, no Dock icon by default), `LSMinimumSystemVersion` 13.0, `VCMachServiceName`, `VCDaemonPlistName`. Uses only build-setting variables that `vc_expand_build_settings` (Packaging/lib/config.sh) and Xcode both resolve: `$(PRODUCT_BUNDLE_IDENTIFIER)`, `$(EXECUTABLE_NAME)`, `$(MARKETING_VERSION)`, `$(CURRENT_PROJECT_VERSION)`, `$(DEVELOPMENT_LANGUAGE)`, `$(PRODUCT_BUNDLE_PACKAGE_TYPE)`, `$(VCHARGE_MACH_SERVICE)`. The committed default prefix is `com.example`. |
| `VibeCharge.entitlements` | Hardened runtime, **no sandbox**, no exceptions (empty dict). |

## Bundle layout expected by the app

```text
VibeCharge.app/Contents/
  Info.plist                                  from App/Info.plist (packaging overwrites version/ids)
  MacOS/VibeChargeApp                         this target (main executable)
  MacOS/vchargd, MacOS/vcharge                daemon and CLI
  Library/LaunchDaemons/<VCDaemonPlistName>   embedded daemon plist for SMAppService
  Resources/Metadata.appintents/              App Intents metadata (see below)
```

## Runtime behaviour that depends on packaging

- **Daemon client:** default is XPC to the privileged daemon (`VCMachServiceName`). `VCHARGE_XPC_USER=1` uses a
  per-user development agent, `VCHARGE_SIMULATED=1` an in-process simulated daemon (no hardware access).
- **Daemon registration:** on launch (privileged mode only) the app calls
  `SMAppService.daemon(plistName: VCDaemonPlistName).register()` when the service is *not registered*.
  It never registers when `/Library/LaunchDaemons/<VCMachServiceName>.plist` exists (installed by the .pkg).
  Settings → General → Background Service shows the status (enabled / needs approval with an
  "Open Login Items…" button / not registered with a "Register" button).
- **`VibeChargeApp --unregister-daemon`:** unregisters the SMAppService daemon and exits without any UI.
  Exit 0 = unregistered or nothing to do (not registered, not in a bundle); 1 = failed or timed out (12 s,
  inside the uninstaller's 15 s budget).
- **Notifications** (macOS calibration notice, discharge finished, heat protection, ...) are posted only when the
  process runs from a `.app` bundle; `swift run` and tests silently skip them.

## App Intents (Shortcuts, PID F09)

`swift build` compiles the intents (in `Sources/VibeChargeUI/Intents/`) and, with the Swift Build backend used by
current toolchains, also emits `*.swiftconstvalues` files, but it does **not** run Xcode's "Extract App Intents
Metadata" step. Without `Contents/Resources/Metadata.appintents` Shortcuts does not list any VibeCharge action.

Two ways to produce it:

1. **Xcode app target (authoritative).** Build the app with Xcode; the "Extract App Intents Metadata" build phase
   runs automatically. The intents live in the `VibeChargeUI` package library, which is statically linked; on
   macOS 13 Xcode only extracts metadata from the app target itself, so either compile
   `Sources/VibeChargeUI/Intents/*.swift` into the app target, or (macOS 14+) export them via an `AppIntentsPackage`.
2. **Manual step after `swift build` (verified to produce metadata, runtime pick-up by Shortcuts not yet tested):**

   ```bash
   OBJ=$(swift build --show-bin-path)/../Intermediates.noindex/VibeCharge.build/<Debug|Release>/VibeChargeUI-t.build/Objects-normal/<arch>
   ls "$PWD"/Sources/VibeChargeUI/*/*.swift > build/aim-sources.txt
   ls "$OBJ"/*.swiftconstvalues            > build/aim-const.txt
   xcrun appintentsmetadataprocessor \
     --output "$APP/Contents/Resources" \
     --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
     --module-name VibeChargeUI --sdk-root "$(xcrun --show-sdk-path)" \
     --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" \
     --platform-family macOS --deployment-target 13.0 --target-triple arm64-apple-macos13.0 \
     --source-file-list build/aim-sources.txt --swift-const-vals-list build/aim-const.txt
   ```

   The exact `$OBJ` path depends on the SwiftPM build backend; locate it with
   `find .build -name AppIntents.swiftconstvalues`. On this toolchain the output contained all 14 actions and the
   10 App Shortcuts. Running the processor a second time for module `VibeChargeApp` with
   `--static-metadata-file-list` pointing at that output failed ("Failed to decode metadata"), so the
   `VibeChargeUI` output is copied as is. Run this before signing (it adds files to the sealed bundle).

   `Packaging/build-app.sh` now runs this step automatically (best effort, before signing).

The "Set MagSafe LED" shortcut sends `DaemonRequest.setLED`; the daemon answers "Not available on this Mac" unless
experimental SMC writes are enabled. The limit slider uses `StatusSnapshot.limitSteps` (80…100 by 5 on the native
macOS limit).

## Visual check without launching the app

```bash
VC_UI_SNAPSHOT_DIR=build/ui-snapshots swift test --filter VibeChargeUITests.SnapshotTests
```

Renders the popover (each preset, light/dark, calibrating, read-only, unreachable, edit mode), menu bar labels,
power-flow states, dashboard and every Settings section to PNGs in `build/` (git-ignored). Nothing is shown on screen.
