# Packaging

Build, sign, notarize and package VibeCharge (PID §7.4, §10 Phase 5). End-user instructions are in
[`docs/install.md`](../docs/install.md).

Nothing in this directory contains a Team ID, signing identity, key, password or personal data (PID §14).
Those come from the git-ignored `Config/Local.xcconfig` (copy `Config/Local.xcconfig.example`) or from
environment variables, and every generated file goes to `build/` (git-ignored).

## Files

| File | Purpose |
|---|---|
| `lib/config.sh` | Shared config + helpers. Parses `Config/Local.xcconfig` (never sources it), applies env overrides, derives identifiers, renders templates. |
| `build-app.sh` | `swift build` + assemble `build/VibeCharge.app`; optional signing. |
| `notarize.sh` | `notarytool submit --keychain-profile … --wait`, staple, Gatekeeper check. |
| `make-dmg.sh` | `build/VibeCharge-<v>.dmg` (UDZO, app + `/Applications` link), optional signing. |
| `make-pkg.sh` | `build/VibeCharge-<v>.pkg` (app + classic LaunchDaemon + scripts), optional signing. |
| `make-release-metadata.sh` | Renders the Homebrew cask and Sparkle appcast for a finished dmg into `build/release/`. |
| `uninstall.sh` | Uninstaller (root). Self-contained; also shipped as `VibeCharge.app/Contents/Resources/uninstall.sh`. |
| `entitlements/helper.entitlements` | Hardened-runtime entitlements for `vchargd`/`vcharge` (empty), app fallback. |
| `templates/Info.plist.template` | App Info.plist, used only when `App/Info.plist` doesn't exist. |
| `templates/SMAppService.daemon.plist.template` | Daemon plist embedded in the app for `SMAppService.daemon`. |
| `templates/LaunchDaemon.plist.template` | Classic `/Library/LaunchDaemons` plist installed by the .pkg. |
| `templates/pkg-scripts/{preinstall,postinstall}.template` | Package scripts. |
| `templates/Distribution.xml.template` | productbuild distribution (macOS 13+, system domain only). |
| `templates/vibecharge.rb.template` | Homebrew cask. |
| `templates/appcast.xml.template` | Sparkle 2 appcast (EdDSA signature placeholder). |
| `templates/dev-agent.md` | Note: running the daemon as an unsigned per-user dev agent instead. |

Every script supports `--help`. Scripts that sign or package support `--dry-run` (prints the
`codesign`/`hdiutil`/`pkgbuild`/`notarytool` commands without running them).

## Configuration

| Key | Needed for | Default |
|---|---|---|
| `BUNDLE_ID_PREFIX` | everything | `com.example` |
| `DEVELOPMENT_TEAM` | `--sign` (app, pkg) | none. Must be a 10-character Team ID. `XXXXXXXXXX` counts as missing. |
| `CODE_SIGN_IDENTITY` | `--sign` (app, dmg) | none. E.g. `Developer ID Application`. |
| `INSTALLER_SIGN_IDENTITY` | `make-pkg.sh --sign` | `Developer ID Installer` |
| `NOTARY_PROFILE` | `notarize.sh` | none. A `notarytool store-credentials` keychain profile *name*. |
| `VERSION` | | `BuildIdentity.version` in `Sources/VibeChargeCore/DaemonProtocol.swift` |
| `BUILD_NUMBER` | | git commit count, else `1` (`CFBundleVersion`; must increase for Sparkle) |
| `SPARKLE_FEED_URL`, `SPARKLE_PUBLIC_ED_KEY` | optional | omitted from Info.plist when unset |
| `RELEASE_BASE_URL`, `HOMEPAGE_URL` | optional | `https://example.com/…` placeholders |

Precedence: environment > `Config/Local.xcconfig` > default. `VC_XCCONFIG=<path>` selects another file.
Unsigned builds need none of the optional keys. Signing steps fail with a clear message when a key is missing.

Derived identifiers (all from `BUNDLE_ID_PREFIX`):

| Identifier | Value |
|---|---|
| App bundle ID | `<prefix>.vibecharge` |
| Daemon launchd label = Mach service | `<prefix>.vibecharge.daemon` |
| Daemon plist name | `<prefix>.vibecharge.daemon.plist` |
| Code-signing identifiers | app `<prefix>.vibecharge`, CLI `<prefix>.vibecharge.cli`, daemon `<prefix>.vibecharge.daemon` |
| Package identifier | `<prefix>.vibecharge.pkg` |

## App bundle layout

```text
VibeCharge.app/Contents/
  Info.plist                     CFBundleIdentifier, versions, VCMachServiceName, VCDaemonPlistName
  MacOS/VibeChargeApp            menu bar app (main executable)
  MacOS/vchargd                  daemon
  MacOS/vcharge                  CLI
  Library/LaunchDaemons/<prefix>.vibecharge.daemon.plist   for SMAppService.daemon(plistName:)
  Resources/uninstall.sh         uninstaller, with this build's label baked in
```

**Why `Contents/MacOS/vcharge`** and not `Contents/Resources/bin`: an executable in `Contents/MacOS`
belongs to the app bundle (`Bundle.main` is the app). The CLI can therefore read `VCMachServiceName` from
the app's Info.plist, and `vcharge daemon install|uninstall` can call `SMAppService` for the app.
It is also the conventional place for nested helper executables when signing. `/usr/local/bin/vcharge`
(pkg) and Homebrew's `binary` link point at it.

Daemon plists (embedded and classic) set `Label`, `MachServices`, `KeepAlive`, `RunAtLoad`, `ExitTimeOut` 30 s
(time to restore defaults on SIGTERM), stderr to `/var/log/vchargd.log`, and `EnvironmentVariables`:
`VCHARGE_MACH_SERVICE=<prefix>.vibecharge.daemon`, plus `VCHARGE_PEER_REQUIREMENT` **for signed builds only**:

```text
anchor apple generic and certificate leaf[subject.OU] = "<TEAM>" and
  (identifier "<prefix>.vibecharge" or identifier "<prefix>.vibecharge.cli")
```

It's generated from `DEVELOPMENT_TEAM` at build time, syntax-checked with `csreq`, and never committed.
Unsigned and ad-hoc builds have no peer requirement, so the daemon accepts any local client (it logs a warning).
Don't install such builds system-wide except on a test machine.

## Signing modes (`build-app.sh`)

| Mode | What happens | Use |
|---|---|---|
| `--unsigned` (default) | No bundle signature. On Apple silicon the linker's ad-hoc signatures on the executables remain. | Inspecting the bundle, CI. |
| `--adhoc` | `codesign -s -` inside-out. No identity, no peer requirement. | Running the bundle locally. Gatekeeper rejects it once downloaded, and SMAppService won't register it. |
| `--sign` | Developer ID: inside-out (nested frameworks/XPC deepest first, then `vchargd`, `vcharge`, then the app), `--options runtime --timestamp`, entitlements. Requires `DEVELOPMENT_TEAM` + `CODE_SIGN_IDENTITY`. | Releases. |

Entitlements: the app uses `App/VibeCharge.entitlements` when present (with `$(TeamIdentifierPrefix)` and
similar build settings expanded into `build/entitlements/`), otherwise `entitlements/helper.entitlements`.
Info.plist: `App/Info.plist` when present (with `$(PRODUCT_BUNDLE_IDENTIFIER)`, `$(MARKETING_VERSION)`,
`$(CURRENT_PROJECT_VERSION)`, `$(EXECUTABLE_NAME)`, … expanded), otherwise `templates/Info.plist.template`.
Either way the script sets `CFBundleIdentifier`, `CFBundleExecutable`, both versions,
`VCMachServiceName` and `VCDaemonPlistName`.

## Quick start (contributors, unsigned)

```bash
Packaging/build-app.sh                 # debug, unsigned → build/VibeCharge.app
Packaging/build-app.sh --release       # release
Packaging/make-pkg.sh                  # unsigned build/VibeCharge-<v>.pkg (for inspection: pkgutil --payload-files)
Packaging/uninstall.sh --dry-run       # what the uninstaller would do
```

For development without installing anything, see `templates/dev-agent.md`.

## Maintainer release checklist

Placeholders: `<v>` version, `<n>` build number, `<profile>` notarytool keychain profile name.

One-time setup (on the release Mac, never committed):

- [ ] `cp Config/Local.xcconfig.example Config/Local.xcconfig` and fill in `DEVELOPMENT_TEAM`,
      `CODE_SIGN_IDENTITY`, `BUNDLE_ID_PREFIX`, `NOTARY_PROFILE = <profile>`, `SPARKLE_FEED_URL`,
      `SPARKLE_PUBLIC_ED_KEY`, `RELEASE_BASE_URL`, `HOMEPAGE_URL`.
- [ ] Developer ID Application and Developer ID Installer certificates in the login keychain.
- [ ] `xcrun notarytool store-credentials "<profile>"` (stores the credentials in the keychain).
- [ ] Sparkle EdDSA key pair: `generate_keys` keeps the **private** key in the keychain. Only the public
      key goes into `SPARKLE_PUBLIC_ED_KEY`.

Each release:

1. [ ] **Version bump:** `BuildIdentity.version` in `Sources/VibeChargeCore/DaemonProtocol.swift` → `<v>`.
       Release notes. `swift test` passes.
2. [ ] **Build + sign:** `Packaging/build-app.sh --release --universal --sign`
3. [ ] **Notarize + staple the app:** `Packaging/notarize.sh build/VibeCharge.app`
4. [ ] **DMG:** `Packaging/make-dmg.sh --sign`, then `Packaging/notarize.sh build/VibeCharge-<v>.dmg`
5. [ ] **PKG:** `Packaging/make-pkg.sh --sign`, then `Packaging/notarize.sh build/VibeCharge-<v>.pkg`
6. [ ] **Verify:** `spctl -a -vv build/VibeCharge.app`, `pkgutil --check-signature build/VibeCharge-<v>.pkg`,
       `xcrun stapler validate` on each artefact. Test-install the .pkg over SSH on a reference Mac
       (`sudo installer -pkg … -target /`, `vcharge doctor`). Then test the uninstaller.
7. [ ] **Appcast + cask:** `SPARKLE_SIGN_UPDATE=<path to Sparkle bin/sign_update> Packaging/make-release-metadata.sh`
       writes `build/release/appcast.xml` (with `sparkle:edSignature`, `length`) and
       `build/release/vibecharge.rb` (with `sha256`).
8. [ ] **Publish:** upload the dmg and pkg to `RELEASE_BASE_URL`, then the appcast to `SPARKLE_FEED_URL`.
       Commit `vibecharge.rb` to the Homebrew tap (not this repo). Tag the release.
9. [ ] Before pushing anything: run the secret scan (PID §14.2) and check that no `build/` output, xcconfig or
       key was staged.

## Contracts with other work packages / known gaps

- **Mach service name (done).** `BuildIdentity.machServiceName` uses `$VCHARGE_MACH_SERVICE`, then
  `VCMachServiceName` from the enclosing app's Info.plist (resolved through symlinks such as
  `/usr/local/bin/vcharge`), then the placeholder. Verified with a non-default prefix through a symlink.
- **SMAppService registration and `--unregister-daemon` (done, app).** The app registers
  `SMAppService.daemon(plistName: <VCDaemonPlistName>)` only when no classic plist exists, and
  `VibeChargeApp --unregister-daemon` unregisters without UI. Not yet run inside a signed bundle.
- **Enabling writes without a flag (done).** `sudo vcharge daemon writes enable` creates the root-owned marker
  `/Library/Application Support/VibeCharge/enable-writes` and restarts the daemon. Works for both install types.
- **Factory reset before uninstall (done).** `uninstall.sh` runs `vcharge daemon reset-hardware` (undoes persistent
  state such as Intel `BCLM` and suspends control), then boots the daemon out without a SIGTERM/respawn cycle.
- **App Intents metadata (done).** `build-app.sh` runs `appintentsmetadataprocessor` and puts
  `Metadata.appintents` in `Contents/Resources` (best effort; a warning if the tool is missing). Shortcuts pick-up is
  not yet verified.
- **`vcharge daemon install`** prints instructions; `vcharge daemon uninstall` runs the bundled `uninstall.sh`.

## Troubleshooting

- `pkgutil --payload-files` lists `._*` entries: these are AppleDouble records of extended attributes (e.g.
  `com.apple.provenance`, which can't be removed in some environments). `pkgutil --expand-full` extracts the
  payload without any `._` files (they become attributes again). A real install has not been checked yet.
  `make-pkg.sh` strips the attributes it can.
- `codesign` "resource fork, Finder information, or similar detritus not allowed": `build-app.sh` runs
  `xattr -cr` on the bundle before signing. Don't add files to the bundle after that.
- The pkg's `hostArchitectures` follows the built binaries. A non-universal build only installs on that
  architecture. Use `--universal` for releases.
