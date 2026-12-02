#!/bin/bash
# Build the SwiftPM products and assemble build/VibeCharge.app.
#
#   Packaging/build-app.sh [--release] [--universal] [--sign | --adhoc | --unsigned] [--dry-run]
#
#   --release    swift build -c release (default: debug)
#   --universal  arm64 + x86_64 (recommended for releases; needs full Xcode)
#   --sign       Developer ID signing, inside-out, hardened runtime + secure timestamp + entitlements.
#                Requires DEVELOPMENT_TEAM and CODE_SIGN_IDENTITY (Config/Local.xcconfig or env).
#                Also writes VCHARGE_PEER_REQUIREMENT into the embedded daemon plist.
#   --adhoc      ad-hoc signature (`codesign -s -`), no identity, no peer requirement. Runs locally,
#                but Gatekeeper rejects it once downloaded/quarantined, and SMAppService refuses it.
#   --unsigned   (default) leave the bundle unsigned. The linker's ad-hoc signatures on the individual
#                executables remain (Apple silicon), the bundle itself has no seal.
#   --dry-run    do everything except codesign; print the codesign commands instead.
#
# Bundle layout (see Packaging/README.md):
#   VibeCharge.app/Contents/Info.plist
#   VibeCharge.app/Contents/MacOS/VibeChargeApp      menu bar app (main executable)
#   VibeCharge.app/Contents/MacOS/vchargd            root daemon
#   VibeCharge.app/Contents/MacOS/vcharge            CLI (symlinked to /usr/local/bin/vcharge)
#   VibeCharge.app/Contents/Library/LaunchDaemons/<prefix>.vibecharge.daemon.plist   (SMAppService)
#   VibeCharge.app/Contents/Resources/uninstall.sh   uninstaller (sudo)
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

CONFIGURATION=debug
UNIVERSAL=0
SIGN_MODE=unsigned
VC_DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --release) CONFIGURATION=release ;;
        --debug) CONFIGURATION=debug ;;
        --universal) UNIVERSAL=1 ;;
        --sign) SIGN_MODE=developer-id ;;
        --adhoc) SIGN_MODE=adhoc ;;
        --unsigned) SIGN_MODE=unsigned ;;
        --dry-run) VC_DRY_RUN=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) vc_die "unknown option: $1 (see --help)" ;;
    esac
    shift
done
export VC_DRY_RUN

vc_load_config
vc_print_config
if [[ "$SIGN_MODE" == developer-id ]]; then
    vc_require DEVELOPMENT_TEAM CODE_SIGN_IDENTITY
    [[ "$CONFIGURATION" == release ]] || vc_warn "--sign without --release: signing a debug build"
fi

# ---------------------------------------------------------------------------------------------
vc_log "building ($CONFIGURATION$( [[ $UNIVERSAL == 1 ]] && echo ', universal'))"
SWIFT_ARGS=(--package-path "$VC_ROOT" -c "$CONFIGURATION")
[[ $UNIVERSAL == 1 ]] && SWIFT_ARGS+=(--arch arm64 --arch x86_64)
for product in vcharge vchargd "$APP_EXECUTABLE"; do
    swift build "${SWIFT_ARGS[@]}" --product "$product"
done
BIN_DIR="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"
for exe in vcharge vchargd "$APP_EXECUTABLE"; do
    [[ -x "$BIN_DIR/$exe" ]] || vc_die "missing build product $BIN_DIR/$exe"
done

# ---------------------------------------------------------------------------------------------
vc_log "assembling $APP_PATH"
mkdir -p "$BUILD_DIR"
rm -rf "$APP_PATH"
CONTENTS="$APP_PATH/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Library/LaunchDaemons"

# ditto keeps the linker signature and strips nothing; plain cp is fine too.
ditto "$BIN_DIR/$APP_EXECUTABLE" "$CONTENTS/MacOS/$APP_EXECUTABLE"
ditto "$BIN_DIR/vchargd" "$CONTENTS/MacOS/vchargd"
ditto "$BIN_DIR/vcharge" "$CONTENTS/MacOS/vcharge"
printf 'APPL????' > "$CONTENTS/PkgInfo"

# SwiftPM resource bundles (none today); copy any that appear so the app keeps working.
for b in "$BIN_DIR"/*.bundle; do
    [[ -e "$b" ]] || continue
    ditto "$b" "$CONTENTS/Resources/$(basename "$b")"
done
# Optional icon.
for icon in "$VC_ROOT/App/AppIcon.icns" "$VC_ROOT/App/Resources/AppIcon.icns"; do
    if [[ -f "$icon" ]]; then cp "$icon" "$CONTENTS/Resources/AppIcon.icns"; break; fi
done

# Uninstaller inside the bundle, with this build's label baked in as the default.
UNINSTALL_DST="$CONTENTS/Resources/uninstall.sh"
sed "s|^VC_BAKED_LABEL=.*|VC_BAKED_LABEL=\"$DAEMON_LABEL\"|" "$VC_PACKAGING_DIR/uninstall.sh" > "$UNINSTALL_DST"
chmod 755 "$UNINSTALL_DST"

# App Intents metadata for Shortcuts (F09). SwiftPM does not run Xcode's "Extract App Intents Metadata" phase, so do
# it here (see App/README.md). Best effort: without it the app works, but Shortcuts lists no VibeCharge actions.
extract_app_intents() {
    local proc; proc="$(xcrun --find appintentsmetadataprocessor 2>/dev/null)" || { vc_warn "appintentsmetadataprocessor not found; skipping App Intents metadata"; return 0; }
    local work="$BUILD_DIR/app-intents"; rm -rf "$work"; mkdir -p "$work"
    find "$VC_ROOT/Sources/VibeChargeUI" -name '*.swift' > "$work/sources.txt"
    local cfg; cfg="$( [[ "$CONFIGURATION" == release ]] && echo Release || echo Debug )"
    find "$BIN_DIR/../.." -path "*VibeChargeUI-t.build*" -path "*/$cfg/*" -name '*.swiftconstvalues' 2>/dev/null > "$work/const.txt" || true
    [[ -s "$work/const.txt" ]] || find "$BIN_DIR/../.." -path "*VibeChargeUI-t.build*" -name '*.swiftconstvalues' 2>/dev/null > "$work/const.txt" || true
    [[ -s "$work/const.txt" ]] || { vc_warn "no .swiftconstvalues for VibeChargeUI; skipping App Intents metadata"; return 0; }
    local arch; arch="$(uname -m)"
    if ! "$proc" --output "$CONTENTS/Resources" \
        --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
        --module-name VibeChargeUI --sdk-root "$(xcrun --show-sdk-path)" \
        --xcode-version "$(xcodebuild -version 2>/dev/null | awk '/Build version/ {print $3}')" \
        --platform-family macOS --deployment-target 13.0 --target-triple "$arch-apple-macos13.0" \
        --source-file-list "$work/sources.txt" --swift-const-vals-list "$work/const.txt" >"$work/log.txt" 2>&1; then
        vc_warn "App Intents metadata extraction failed (see $work/log.txt); Shortcuts actions will be missing"
    fi
}
if [[ "${VC_DRY_RUN:-0}" == 1 ]]; then vc_log "[dry-run] would extract App Intents metadata"; else extract_app_intents; fi

# TLS identity generator used by vchargd when the HTTP API is bound off-loopback (PID §6.8).
install -m 755 "$VC_ROOT/docs/api/make-tls-identity.sh" "$CONTENTS/Resources/make-tls-identity.sh"

# ---------------------------------------------------------------------------------------------
# Info.plist: App/Info.plist (other work package) when present, else our template.
INFO="$CONTENTS/Info.plist"
if [[ -f "$VC_ROOT/App/Info.plist" ]]; then
    vc_log "Info.plist from App/Info.plist"
    cp "$VC_ROOT/App/Info.plist" "$INFO"
    vc_expand_build_settings "$INFO" || vc_die "App/Info.plist has build settings this script does not know"
else
    vc_log "Info.plist from Packaging/templates/Info.plist.template (App/Info.plist not found)"
    vc_render "$VC_TEMPLATES/Info.plist.template" "$INFO" \
        APP_NAME APP_EXECUTABLE APP_BUNDLE_ID VERSION BUILD_NUMBER MACH_SERVICE DAEMON_PLIST_NAME
fi
# Packaging owns these keys whatever the source.
plset() { plutil -replace "$2" "-$1" "$3" "$INFO"; }
plset string CFBundleIdentifier "$APP_BUNDLE_ID"
plset string CFBundleExecutable "$APP_EXECUTABLE"
plset string CFBundleShortVersionString "$VERSION"
plset string CFBundleVersion "$BUILD_NUMBER"
plset string VCMachServiceName "$MACH_SERVICE"
plset string VCDaemonPlistName "$DAEMON_PLIST_NAME"
plutil -extract LSMinimumSystemVersion raw "$INFO" >/dev/null 2>&1 || plset string LSMinimumSystemVersion 13.0
plutil -extract CFBundlePackageType raw "$INFO" >/dev/null 2>&1 || plset string CFBundlePackageType APPL
[[ -f "$CONTENTS/Resources/AppIcon.icns" ]] && plset string CFBundleIconFile AppIcon
[[ -n "$SPARKLE_FEED_URL" ]] && plset string SUFeedURL "$SPARKLE_FEED_URL"
[[ -n "$SPARKLE_PUBLIC_ED_KEY" ]] && plset string SUPublicEDKey "$SPARKLE_PUBLIC_ED_KEY"
plutil -lint "$INFO" >/dev/null

# ---------------------------------------------------------------------------------------------
# Embedded SMAppService daemon plist.
DAEMON_PLIST="$CONTENTS/Library/LaunchDaemons/$DAEMON_PLIST_NAME"
vc_render "$VC_TEMPLATES/SMAppService.daemon.plist.template" "$DAEMON_PLIST" \
    DAEMON_LABEL DAEMON_PLIST_NAME APP_BUNDLE_ID MACH_SERVICE
if [[ "$SIGN_MODE" == developer-id ]]; then
    PEER_REQUIREMENT="$(vc_peer_requirement)"
    # Validate the requirement language without needing any identity.
    csreq -r "=$PEER_REQUIREMENT" -t >/dev/null || vc_die "generated peer requirement does not parse"
    plutil -replace EnvironmentVariables.VCHARGE_PEER_REQUIREMENT -string "$PEER_REQUIREMENT" "$DAEMON_PLIST"
fi
plutil -lint "$DAEMON_PLIST" >/dev/null

# ---------------------------------------------------------------------------------------------
# Entitlements (rendered into build/, never into the source tree).
ENT_DIR="$BUILD_DIR/entitlements"
mkdir -p "$ENT_DIR"
HELPER_ENT="$VC_PACKAGING_DIR/entitlements/helper.entitlements"
APP_ENT="$ENT_DIR/$APP_NAME.entitlements"
if [[ -f "$VC_ROOT/App/VibeCharge.entitlements" ]]; then
    cp "$VC_ROOT/App/VibeCharge.entitlements" "$APP_ENT"
    if ! vc_expand_build_settings "$APP_ENT"; then
        [[ "$SIGN_MODE" == developer-id ]] && vc_die "unresolved build settings in App/VibeCharge.entitlements"
    fi
else
    cp "$HELPER_ENT" "$APP_ENT"
fi
plutil -lint "$APP_ENT" >/dev/null

# ---------------------------------------------------------------------------------------------
# Signing, inside-out: nested code (frameworks, XPC services, helper apps; e.g. Sparkle later),
# then the helper executables, then the bundle (which signs the main executable and seals resources).
sign() {  # sign <identifier|-> <entitlements|-> <path>
    local ident="$1" ent="$2" path="$3"
    local args=(codesign --force --sign "$SIGN_ID")
    if [[ "$SIGN_MODE" == developer-id ]]; then args+=(--options runtime --timestamp); fi
    [[ "$ident" != - ]] && args+=(--identifier "$ident")
    [[ "$ent" != - ]] && args+=(--entitlements "$ent")
    vc_run "${args[@]}" "$path"
}

# Extended attributes (Finder info, quarantine) break codesign ("detritus not allowed") and turn
# into ._* files in packages.
xattr -cr "$APP_PATH" 2>/dev/null || true

case "$SIGN_MODE" in
    unsigned)
        vc_log "not signing (unsigned build; fine for local testing, not for distribution)" ;;
    adhoc|developer-id)
        if [[ "$SIGN_MODE" == adhoc ]]; then SIGN_ID="-"; else SIGN_ID="$CODE_SIGN_IDENTITY"; fi
        vc_log "signing ($SIGN_MODE)"
        if [[ -d "$CONTENTS/Frameworks" ]]; then
            # Deepest first.
            while IFS= read -r nested; do
                sign - - "$nested"
            done < <(find "$CONTENTS/Frameworks" \( -name '*.xpc' -o -name '*.app' -o -name '*.framework' -o -name '*.dylib' \
                        -o \( -type f -perm -u+x -path '*/Versions/*' ! -name '*.plist' \) \) -print \
                     | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2-)
        fi
        sign "$DAEMON_SIGNING_ID" "$HELPER_ENT" "$CONTENTS/MacOS/vchargd"
        sign "$CLI_SIGNING_ID" "$HELPER_ENT" "$CONTENTS/MacOS/vcharge"
        sign - "$APP_ENT" "$APP_PATH"
        if [[ "$VC_DRY_RUN" != 1 ]]; then
            vc_run codesign --verify --deep --strict --verbose=2 "$APP_PATH"
        fi
        ;;
esac

vc_log "done: $APP_PATH ($VERSION build $BUILD_NUMBER, $SIGN_MODE)"
[[ "$SIGN_MODE" == developer-id ]] && echo "next: Packaging/notarize.sh \"$APP_PATH\""
exit 0
