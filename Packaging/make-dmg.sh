#!/bin/bash
# Create a drag-to-install disk image: VibeCharge.app + an /Applications symlink.
#
#   Packaging/make-dmg.sh [--app build/VibeCharge.app] [--sign] [--dry-run]
#
#   --sign     sign the .dmg with CODE_SIGN_IDENTITY (Developer ID Application), then notarize it:
#              Packaging/notarize.sh build/VibeCharge-<version>.dmg
#   --dry-run  stage the folder but print the hdiutil/codesign commands instead of running them
#
# Output: build/VibeCharge-<version>.dmg (UDZO, HFS+ so it mounts on every supported macOS).
# Notarize and staple the .app BEFORE building the dmg, so the app inside is stapled too.
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

SIGN=0
VC_DRY_RUN=0
APP_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) APP_ARG="${2:?--app needs a path}"; shift ;;
        --sign) SIGN=1 ;;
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
if [[ $SIGN == 1 ]]; then
    vc_require CODE_SIGN_IDENTITY
    codesign --verify --deep --strict "$APP_PATH" || vc_die "--sign requires a signed app"
    xcrun stapler validate "$APP_PATH" >/dev/null 2>&1 || vc_warn "the app is not stapled yet (run notarize.sh on it first)"
fi

STAGE="$BUILD_DIR/dmg-stage"
OUT="$BUILD_DIR/$APP_NAME-$VERSION.dmg"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP_PATH" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT"
vc_run hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT"
if [[ $SIGN == 1 ]]; then
    vc_run codesign --force --sign "$CODE_SIGN_IDENTITY" --timestamp "$OUT"
fi
[[ "$VC_DRY_RUN" == 1 ]] && { vc_log "dry run: staged $STAGE"; exit 0; }
rm -rf "$STAGE"
vc_run hdiutil verify "$OUT"
vc_log "done: $OUT"
[[ $SIGN == 1 ]] && echo "next: Packaging/notarize.sh \"$OUT\""
exit 0
