#!/bin/bash
# Render release metadata for a finished (notarized, stapled) dmg into build/release/:
#   vibecharge.rb   Homebrew cask (version, sha256, URL)
#   appcast.xml     Sparkle 2 appcast with one item (length, EdDSA signature)
#
#   Packaging/make-release-metadata.sh [--dmg build/VibeCharge-<v>.dmg] [--ed-signature <sig>]
#
# URLs: RELEASE_BASE_URL (download folder), SPARKLE_FEED_URL (appcast), HOMEPAGE_URL. Unset values
# become https://example.com/… placeholders, which is what the repository may contain.
# EdDSA signature: --ed-signature, else $SPARKLE_ED_SIGNATURE, else Sparkle's sign_update at
# $SPARKLE_SIGN_UPDATE (reads the private key from the maintainer's keychain), else a placeholder.
# The private key is never read from, or written to, the repository.
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(dirname "$0")/lib/config.sh"

DMG=""
ED_SIGNATURE="${SPARKLE_ED_SIGNATURE:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dmg) DMG="${2:?--dmg needs a path}"; shift ;;
        --ed-signature) ED_SIGNATURE="${2:?}"; shift ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) vc_die "unknown option: $1 (see --help)" ;;
    esac
    shift
done

vc_load_config
DMG="${DMG:-$BUILD_DIR/$APP_NAME-$VERSION.dmg}"
[[ -f "$DMG" ]] || vc_die "dmg not found: $DMG (run make-dmg.sh first)"

RELEASE_BASE_URL="${RELEASE_BASE_URL:-https://example.com/vibecharge/releases}"
APPCAST_URL="${SPARKLE_FEED_URL:-https://example.com/vibecharge/appcast.xml}"
HOMEPAGE_URL="${HOMEPAGE_URL:-https://example.com/vibecharge}"
DMG_URL="${RELEASE_BASE_URL%/}/$(basename "$DMG")"
RELEASE_NOTES_URL="${RELEASE_NOTES_URL:-${RELEASE_BASE_URL%/}/$VERSION.html}"
DMG_SHA256="$(shasum -a 256 "$DMG" | awk '{ print $1 }')"
DMG_LENGTH="$(stat -f %z "$DMG")"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

if [[ -z "$ED_SIGNATURE" && -n "${SPARKLE_SIGN_UPDATE:-}" && -x "${SPARKLE_SIGN_UPDATE}" ]]; then
    # sign_update prints: sparkle:edSignature="…" length="…"
    ED_SIGNATURE="$("$SPARKLE_SIGN_UPDATE" "$DMG" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
fi
if [[ -z "$ED_SIGNATURE" ]]; then
    ED_SIGNATURE="REPLACE_WITH_EDDSA_SIGNATURE_FROM_sign_update"
    vc_warn "no EdDSA signature: appcast.xml contains a placeholder (Sparkle will reject it until replaced)"
fi

OUT="$BUILD_DIR/release"
mkdir -p "$OUT"
vc_render "$VC_TEMPLATES/vibecharge.rb.template" "$OUT/vibecharge.rb" \
    VERSION DMG_SHA256 DMG_URL HOMEPAGE_URL APPCAST_URL DAEMON_LABEL APP_BUNDLE_ID
vc_render "$VC_TEMPLATES/appcast.xml.template" "$OUT/appcast.xml" \
    APPCAST_URL VERSION BUILD_NUMBER PUB_DATE RELEASE_NOTES_URL DMG_URL DMG_LENGTH ED_SIGNATURE
xmllint --noout "$OUT/appcast.xml"
ruby -c "$OUT/vibecharge.rb" >/dev/null 2>&1 || vc_warn "ruby -c could not check vibecharge.rb (ruby missing?)"

vc_log "wrote $OUT/vibecharge.rb and $OUT/appcast.xml"
printf '    sha256 %s\n    length %s\n    url    %s\n' "$DMG_SHA256" "$DMG_LENGTH" "$DMG_URL"
