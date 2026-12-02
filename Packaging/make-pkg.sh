#!/bin/bash
# Build an installer package: VibeCharge.app → /Applications, a classic LaunchDaemon plist →
# /Library/LaunchDaemons/<prefix>.vibecharge.daemon.plist, plus pre/postinstall scripts.
# This is the headless-friendly path (spike S11): `sudo installer -pkg VibeCharge-<v>.pkg -target /`
# works over SSH with no Login Items approval.
#
#   Packaging/make-pkg.sh [--app build/VibeCharge.app] [--sign] [--enable-writes] [--dry-run]
#
#   --app <path>      app to package (default build/VibeCharge.app; run build-app.sh first)
#   --sign            sign with INSTALLER_SIGN_IDENTITY ("Developer ID Installer" by default);
#                     also requires DEVELOPMENT_TEAM (peer requirement in the daemon plist)
#   --enable-writes   bake --enable-writes into the daemon arguments (owner's own machines only;
#                     the default package is read-only until the owner enables writes)
#   --dry-run         print pkgbuild/productbuild commands instead of running them
#
# Output: build/VibeCharge-<version>.pkg (and build/pkg/ intermediates).
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

SIGN=0
ENABLE_WRITES=0
VC_DRY_RUN=0
APP_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) APP_ARG="${2:?--app needs a path}"; shift ;;
        --sign) SIGN=1 ;;
        --enable-writes) ENABLE_WRITES=1 ;;
        --dry-run) VC_DRY_RUN=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) vc_die "unknown option: $1 (see --help)" ;;
    esac
    shift
done
export VC_DRY_RUN

vc_load_config
[[ -n "$APP_ARG" ]] && APP_PATH="$APP_ARG"
[[ -d "$APP_PATH" ]] || vc_die "app not found: $APP_PATH (run Packaging/build-app.sh first)"
[[ $SIGN == 1 ]] && vc_require DEVELOPMENT_TEAM INSTALLER_SIGN_IDENTITY

APP_BID="$(plutil -extract CFBundleIdentifier raw "$APP_PATH/Contents/Info.plist")"
[[ "$APP_BID" == "$APP_BUNDLE_ID" ]] || vc_die "app bundle id '$APP_BID' does not match BUNDLE_ID_PREFIX ($APP_BUNDLE_ID)"
for exe in VibeChargeApp vchargd vcharge; do
    [[ -x "$APP_PATH/Contents/MacOS/$exe" ]] || vc_die "app is missing Contents/MacOS/$exe"
done
if [[ $SIGN == 1 ]] && ! codesign --verify --strict "$APP_PATH" 2>/dev/null; then
    vc_die "--sign requires a signed app (Packaging/build-app.sh --release --sign)"
fi

# Architectures for the Distribution hostArchitectures attribute.
ARCHS="$(lipo -archs "$APP_PATH/Contents/MacOS/vchargd" 2>/dev/null || echo arm64)"
HOST_ARCHS="$(echo "$ARCHS" | tr ' ' '\n' | grep -E '^(arm64|x86_64)$' | paste -sd, -)"
[[ -n "$HOST_ARCHS" ]] || HOST_ARCHS="arm64,x86_64"

WORK="$BUILD_DIR/pkg"
ROOT="$WORK/root"
SCRIPTS="$WORK/scripts"
COMPONENT_PKG="VibeCharge-component.pkg"
OUT="$BUILD_DIR/$APP_NAME-$VERSION.pkg"
rm -rf "$WORK"
mkdir -p "$ROOT/Applications" "$ROOT/Library/LaunchDaemons" "$SCRIPTS"

vc_log "staging payload in $ROOT"
ditto --noextattr --noqtn "$APP_PATH" "$ROOT/Applications/$APP_NAME.app"

PLIST="$ROOT/Library/LaunchDaemons/$DAEMON_LABEL.plist"
vc_render "$VC_TEMPLATES/LaunchDaemon.plist.template" "$PLIST" DAEMON_LABEL MACH_SERVICE INSTALL_APP_PATH
if [[ $ENABLE_WRITES == 1 ]]; then
    /usr/libexec/PlistBuddy -c "Add :ProgramArguments: string --enable-writes" "$PLIST"
    vc_warn "package enables hardware writes (--enable-writes)"
fi
# Peer requirement: copy whatever the signed app embedded, so both install paths agree.
EMBEDDED="$APP_PATH/Contents/Library/LaunchDaemons/$DAEMON_PLIST_NAME"
REQ="$(plutil -extract EnvironmentVariables.VCHARGE_PEER_REQUIREMENT raw "$EMBEDDED" 2>/dev/null || true)"
if [[ -z "$REQ" && $SIGN == 1 ]]; then REQ="$(vc_peer_requirement)"; fi
if [[ -n "$REQ" ]]; then
    plutil -replace EnvironmentVariables.VCHARGE_PEER_REQUIREMENT -string "$REQ" "$PLIST"
else
    vc_warn "no peer requirement (unsigned build): any local process may talk to the daemon"
fi
plutil -lint "$PLIST" >/dev/null
chmod 644 "$PLIST"

vc_render "$VC_TEMPLATES/pkg-scripts/preinstall.template" "$SCRIPTS/preinstall" DAEMON_LABEL
vc_render "$VC_TEMPLATES/pkg-scripts/postinstall.template" "$SCRIPTS/postinstall" DAEMON_LABEL MACH_SERVICE INSTALL_APP_PATH
chmod 755 "$SCRIPTS/preinstall" "$SCRIPTS/postinstall"
bash -n "$SCRIPTS/preinstall"
bash -n "$SCRIPTS/postinstall"

# Component plist: never relocate the app onto some other copy the installer finds (e.g. a build dir).
COMPONENT_PLIST="$WORK/component.plist"
pkgbuild --analyze --root "$ROOT" "$COMPONENT_PLIST" >/dev/null
i=0
while plutil -extract "$i" xml1 -o /dev/null "$COMPONENT_PLIST" 2>/dev/null; do
    plutil -replace "$i.BundleIsRelocatable" -bool NO "$COMPONENT_PLIST"
    plutil -replace "$i.BundleIsVersionChecked" -bool NO "$COMPONENT_PLIST"
    plutil -replace "$i.BundleOverwriteAction" -string upgrade "$COMPONENT_PLIST"
    i=$((i + 1))
done

vc_log "pkgbuild"
# No AppleDouble (._*) entries or quarantine/provenance attributes in the payload.
xattr -cr "$ROOT" 2>/dev/null || true
export COPYFILE_DISABLE=1
vc_run pkgbuild --root "$ROOT" --component-plist "$COMPONENT_PLIST" --scripts "$SCRIPTS" \
    --identifier "$PKG_ID" --version "$VERSION" --install-location / --ownership recommended \
    "$WORK/$COMPONENT_PKG"

vc_render "$VC_TEMPLATES/Distribution.xml.template" "$WORK/Distribution.xml" \
    APP_NAME VERSION BUNDLE_ID_PREFIX HOST_ARCHS PKG_ID COMPONENT_PKG
xmllint --noout "$WORK/Distribution.xml"

vc_log "productbuild"
PB=(productbuild --distribution "$WORK/Distribution.xml" --package-path "$WORK")
[[ $SIGN == 1 ]] && PB+=(--sign "$INSTALLER_SIGN_IDENTITY" --timestamp)
rm -f "$OUT"
vc_run "${PB[@]}" "$OUT"

if [[ "$VC_DRY_RUN" != 1 ]]; then
    [[ $SIGN == 1 ]] && vc_run pkgutil --check-signature "$OUT"
    vc_log "done: $OUT"
    echo "install (local or over SSH):  sudo installer -pkg \"$(basename "$OUT")\" -target /"
    [[ $SIGN == 1 ]] && echo "next: Packaging/notarize.sh \"$OUT\""
fi
exit 0
