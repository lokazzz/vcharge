#!/bin/bash
# Notarize and staple a signed VibeCharge.app, .dmg or .pkg.
#
#   Packaging/notarize.sh <VibeCharge.app | file.dmg | file.pkg> [--dry-run]
#
# Credentials never touch the repo or the command line: notarytool reads them from a keychain
# profile you create once (interactive; stores an app-specific password or API key in YOUR keychain):
#     xcrun notarytool store-credentials "<profile-name>"
# and then name that profile in Config/Local.xcconfig (NOTARY_PROFILE = <profile-name>) or the env.
# The script refuses to run without it.
#
# .app: zipped with ditto, submitted, the .app is stapled. .dmg/.pkg: submitted and stapled directly.
# On rejection the notarization log is fetched to build/notary/<name>.log.
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

TARGET=""
VC_DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) VC_DRY_RUN=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) vc_die "unknown option: $1" ;;
        *) [[ -z "$TARGET" ]] || vc_die "only one target"; TARGET="$1" ;;
    esac
    shift
done
export VC_DRY_RUN
[[ -n "$TARGET" ]] || vc_die "usage: $0 <VibeCharge.app|file.dmg|file.pkg> [--dry-run]"
[[ -e "$TARGET" ]] || vc_die "not found: $TARGET"
TARGET="${TARGET%/}"

vc_load_config
vc_require NOTARY_PROFILE

NAME="$(basename "$TARGET")"
NOTARY_DIR="$BUILD_DIR/notary"
mkdir -p "$NOTARY_DIR"

# Refuse unsigned input: notarization would only fail later, after an upload.
case "$TARGET" in
    *.app)
        codesign --verify --deep --strict "$TARGET" || vc_die "$NAME is not validly signed (build-app.sh --sign)"
        CS_INFO="$(codesign -dvv "$TARGET" 2>&1 || true)"
        [[ "$CS_INFO" == *flags=*runtime* ]] || vc_die "$NAME lacks the hardened runtime"
        SUBMIT="$NOTARY_DIR/${NAME%.app}.zip"
        rm -f "$SUBMIT"
        vc_run ditto -c -k --sequesterRsrc --keepParent "$TARGET" "$SUBMIT"
        ;;
    *.dmg)
        codesign --verify --strict "$TARGET" || vc_die "$NAME is not signed (make-dmg.sh --sign)"
        SUBMIT="$TARGET" ;;
    *.pkg)
        PKG_SIG="$(pkgutil --check-signature "$TARGET" 2>&1 || true)"
        [[ "$PKG_SIG" == *"Developer ID Installer"* ]] \
            || vc_die "$NAME is not signed with a Developer ID Installer certificate (make-pkg.sh --sign)"
        SUBMIT="$TARGET" ;;
    *) vc_die "unsupported target (expected .app, .dmg or .pkg): $NAME" ;;
esac

RESULT="$NOTARY_DIR/$NAME.json"
vc_log "submitting $NAME (waits for the result)"
if [[ "$VC_DRY_RUN" == 1 ]]; then
    vc_run xcrun notarytool submit "$SUBMIT" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json
    vc_run xcrun stapler staple "$TARGET"
    exit 0
fi
set +e
xcrun notarytool submit "$SUBMIT" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$RESULT"
rc=$?
set -e
STATUS="$(plutil -extract status raw "$RESULT" 2>/dev/null || echo unknown)"
ID="$(plutil -extract id raw "$RESULT" 2>/dev/null || echo "")"
vc_log "notarization status: $STATUS${ID:+ (submission $ID)}"
if [[ $rc -ne 0 || "$STATUS" != "Accepted" ]]; then
    if [[ -n "$ID" ]]; then
        xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" "$NOTARY_DIR/$NAME.log" || true
        vc_warn "log: $NOTARY_DIR/$NAME.log"
    fi
    vc_die "notarization failed for $NAME"
fi

vc_log "stapling"
vc_run xcrun stapler staple "$TARGET"
vc_run xcrun stapler validate "$TARGET"

vc_log "Gatekeeper assessment"
case "$TARGET" in
    *.app) vc_run spctl --assess --type execute -vv "$TARGET" ;;
    *.dmg) vc_run spctl --assess --type open --context context:primary-signature -vv "$TARGET" ;;
    *.pkg) vc_run spctl --assess --type install -vv "$TARGET" ;;
esac
[[ "$SUBMIT" == "$NOTARY_DIR"/*.zip ]] && rm -f "$SUBMIT"
vc_log "done: $TARGET is notarized and stapled"
