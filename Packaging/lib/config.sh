# shellcheck shell=bash
# VibeCharge packaging: shared configuration and helpers. Sourced by the Packaging/*.sh scripts.
#
# Values come from (highest precedence first):
#   1. environment variables
#   2. Config/Local.xcconfig (git-ignored; see Config/Local.xcconfig.example)
#   3. neutral defaults (BUNDLE_ID_PREFIX=com.example, nothing else)
#
# The xcconfig is PARSED, never sourced: only `KEY = VALUE` lines are read, `//` comment lines are
# skipped, and values may contain spaces. Inline `// comments` after a value are NOT stripped
# (so URLs work); keep comments on their own line.
#
# Exported after `vc_load_config`:
#   VC_ROOT              repository root
#   BUNDLE_ID_PREFIX     reverse-DNS prefix (default com.example)
#   DEVELOPMENT_TEAM     Apple Team ID (only needed for signing)
#   CODE_SIGN_IDENTITY   codesign identity, e.g. "Developer ID Application" (only needed for signing)
#   INSTALLER_SIGN_IDENTITY  productbuild identity, default "Developer ID Installer" (signed pkg only)
#   NOTARY_PROFILE       notarytool keychain profile name (notarization only; never a password)
#   VERSION              marketing version (default: BuildIdentity.version in DaemonProtocol.swift)
#   BUILD_NUMBER         CFBundleVersion (default: git commit count, else 1)
#   SPARKLE_FEED_URL, SPARKLE_PUBLIC_ED_KEY   optional; written into Info.plist when set
#   RELEASE_BASE_URL, HOMEPAGE_URL   optional; URLs for the cask/appcast (example.com placeholders otherwise)
# Derived:
#   APP_NAME=VibeCharge  APP_BUNDLE_ID=<prefix>.vibecharge  DAEMON_LABEL=<prefix>.vibecharge.daemon
#   CLI_SIGNING_ID=<prefix>.vibecharge.cli  PKG_ID=<prefix>.vibecharge.pkg  BUILD_DIR=<root>/build

VC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VC_PACKAGING_DIR="$(cd "$VC_LIB_DIR/.." && pwd)"
VC_ROOT="${VC_ROOT:-$(cd "$VC_PACKAGING_DIR/.." && pwd)}"
VC_TEMPLATES="$VC_PACKAGING_DIR/templates"

# Bash 5.2 treats '&' in ${var//pat/rep} specially; we never rely on it, but be explicit.
shopt -u patsub_replacement 2>/dev/null || true

# ---------------------------------------------------------------------------------------------
# Logging
vc_log()  { printf '==> %s\n' "$*"; }
vc_warn() { printf 'warning: %s\n' "$*" >&2; }
vc_die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# Print a command (shell-quoted) and run it, or only print it when VC_DRY_RUN=1.
vc_run() {
    local q; q="$(printf '%q ' "$@")"
    if [[ "${VC_DRY_RUN:-0}" == 1 ]]; then
        printf '[dry-run] %s\n' "${q% }"
        return 0
    fi
    printf '+ %s\n' "${q% }"
    "$@"
}

# ---------------------------------------------------------------------------------------------
# Config loading

# Keys read from Config/Local.xcconfig. Anything else in the file is ignored.
VC_CONFIG_KEYS="BUNDLE_ID_PREFIX DEVELOPMENT_TEAM CODE_SIGN_IDENTITY INSTALLER_SIGN_IDENTITY NOTARY_PROFILE VERSION BUILD_NUMBER SPARKLE_FEED_URL SPARKLE_PUBLIC_ED_KEY RELEASE_BASE_URL HOMEPAGE_URL"

_vc_is_config_key() {
    local k
    for k in $VC_CONFIG_KEYS; do [[ "$k" == "$1" ]] && return 0; done
    return 1
}

# Parse one xcconfig file; set a key only if it is not already set in the environment.
_vc_parse_xcconfig() {
    local file="$1" line key value
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        # trim leading whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == //* || "$line" == \#* ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"; value="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"          # rtrim key
        value="${value#"${value%%[![:space:]]*}"}"     # ltrim value
        value="${value%"${value##*[![:space:]]}"}"     # rtrim value
        value="${value%;}"                             # tolerate a trailing ';'
        _vc_is_config_key "$key" || continue
        if [[ -z "${!key:-}" ]]; then
            printf -v "$key" '%s' "$value"
        fi
    done < "$file"
}

# Extract BuildIdentity.version from the Swift source.
_vc_source_version() {
    local f="$VC_ROOT/Sources/VibeChargeCore/DaemonProtocol.swift"
    [[ -f "$f" ]] || return 0
    sed -n 's/.*static let version *= *"\([^"]*\)".*/\1/p' "$f" | head -n 1
}

vc_load_config() {
    local xcconfig="${VC_XCCONFIG:-$VC_ROOT/Config/Local.xcconfig}"
    if [[ -f "$xcconfig" ]]; then
        _vc_parse_xcconfig "$xcconfig"
        VC_CONFIG_SOURCE="$xcconfig"
    else
        VC_CONFIG_SOURCE="(none; using environment and defaults)"
    fi

    BUNDLE_ID_PREFIX="${BUNDLE_ID_PREFIX:-com.example}"
    DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}"
    CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-}"
    INSTALLER_SIGN_IDENTITY="${INSTALLER_SIGN_IDENTITY:-Developer ID Installer}"
    NOTARY_PROFILE="${NOTARY_PROFILE:-}"
    SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-}"
    SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-}"
    RELEASE_BASE_URL="${RELEASE_BASE_URL:-}"

    if [[ -z "${VERSION:-}" ]]; then VERSION="$(_vc_source_version)"; fi
    [[ -n "${VERSION:-}" ]] || vc_die "could not determine VERSION (set VERSION=x.y.z)"
    if [[ -z "${BUILD_NUMBER:-}" ]]; then
        BUILD_NUMBER="$(git -C "$VC_ROOT" rev-list --count HEAD 2>/dev/null || true)"
        BUILD_NUMBER="${BUILD_NUMBER:-1}"
    fi

    [[ "$BUNDLE_ID_PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]] \
        || vc_die "BUNDLE_ID_PREFIX '$BUNDLE_ID_PREFIX' is not a valid reverse-DNS prefix"
    [[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}([-+][0-9A-Za-z.]+)?$ ]] || vc_die "VERSION '$VERSION' is not x.y.z"
    [[ "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || vc_die "BUILD_NUMBER '$BUILD_NUMBER' must be numeric (x[.y[.z]])"

    APP_NAME="VibeCharge"
    APP_EXECUTABLE="VibeChargeApp"
    APP_BUNDLE_ID="$BUNDLE_ID_PREFIX.vibecharge"
    DAEMON_LABEL="$BUNDLE_ID_PREFIX.vibecharge.daemon"   # launchd Label == Mach service name
    MACH_SERVICE="$DAEMON_LABEL"
    DAEMON_PLIST_NAME="$DAEMON_LABEL.plist"
    CLI_SIGNING_ID="$BUNDLE_ID_PREFIX.vibecharge.cli"
    DAEMON_SIGNING_ID="$DAEMON_LABEL"
    PKG_ID="$BUNDLE_ID_PREFIX.vibecharge.pkg"
    BUILD_DIR="${BUILD_DIR:-$VC_ROOT/build}"
    APP_PATH="${APP_PATH:-$BUILD_DIR/$APP_NAME.app}"
    INSTALL_APP_PATH="/Applications/$APP_NAME.app"

    export VC_ROOT BUNDLE_ID_PREFIX DEVELOPMENT_TEAM CODE_SIGN_IDENTITY INSTALLER_SIGN_IDENTITY NOTARY_PROFILE \
        VERSION BUILD_NUMBER SPARKLE_FEED_URL SPARKLE_PUBLIC_ED_KEY RELEASE_BASE_URL \
        APP_NAME APP_EXECUTABLE APP_BUNDLE_ID DAEMON_LABEL MACH_SERVICE DAEMON_PLIST_NAME CLI_SIGNING_ID \
        DAEMON_SIGNING_ID PKG_ID BUILD_DIR APP_PATH INSTALL_APP_PATH
}

vc_print_config() {
    vc_log "config: ${VC_CONFIG_SOURCE}"
    printf '    BUNDLE_ID_PREFIX=%s  VERSION=%s (%s)\n' "$BUNDLE_ID_PREFIX" "$VERSION" "$BUILD_NUMBER"
    printf '    APP_BUNDLE_ID=%s  DAEMON_LABEL=%s\n' "$APP_BUNDLE_ID" "$DAEMON_LABEL"
    # Team ID / identity are deliberately not echoed (they end up in CI logs).
    printf '    DEVELOPMENT_TEAM=%s  CODE_SIGN_IDENTITY=%s  NOTARY_PROFILE=%s\n' \
        "$( [[ -n "$DEVELOPMENT_TEAM" ]] && echo set || echo unset)" \
        "$( [[ -n "$CODE_SIGN_IDENTITY" ]] && echo set || echo unset)" \
        "$( [[ -n "$NOTARY_PROFILE" ]] && echo set || echo unset)"
}

# Is a value a real setting (not empty and not an example placeholder)?
_vc_is_placeholder() {
    case "$1" in
        ""|XXXXXXXXXX|*XXXX*|*REPLACE*|*example-profile*) return 0 ;;
        *) return 1 ;;
    esac
}

# Fail unless every named variable has a real (non-placeholder) value. Used only by signing,
# notarization and signed-package steps; unsigned builds need none of these.
vc_require() {
    local missing="" k
    for k in "$@"; do
        if _vc_is_placeholder "${!k:-}"; then missing="$missing $k"; fi
    done
    if [[ -n "$missing" ]]; then
        vc_die "missing required setting(s):$missing
       Set them in Config/Local.xcconfig (copy Config/Local.xcconfig.example) or in the environment.
       Unsigned builds don't need them: run without --sign."
    fi
    if [[ " $* " == *" DEVELOPMENT_TEAM "* ]] && ! [[ "$DEVELOPMENT_TEAM" =~ ^[A-Z0-9]{10}$ ]]; then
        vc_die "DEVELOPMENT_TEAM must be a 10-character Team ID"
    fi
}

# Code-signing requirement the daemon applies to XPC peers (PID §6.5, §14.2). Generated, never
# hard-coded: only binaries signed by DEVELOPMENT_TEAM with our app or CLI identifier may connect.
vc_peer_requirement() {
    printf 'anchor apple generic and certificate leaf[subject.OU] = "%s" and (identifier "%s" or identifier "%s")' \
        "$DEVELOPMENT_TEAM" "$APP_BUNDLE_ID" "$CLI_SIGNING_ID"
}

# ---------------------------------------------------------------------------------------------
# Template rendering: replaces @NAME@ with the value of $NAME for every name given.
# Literal replacement (no regex/escaping issues). Fails on any @UPPER_CASE@ left over.
#   vc_render <template> <output> NAME1 NAME2 ...
vc_render() {
    local template="$1" out="$2"; shift 2
    local names="$*" k
    [[ -f "$template" ]] || vc_die "template not found: $template"
    for k in $names; do export "VCR_$k=${!k-}"; done
    VCR_NAMES="$names" awk '
        BEGIN { n = split(ENVIRON["VCR_NAMES"], names, " ") }
        {
            line = $0
            for (i = 1; i <= n; i++) {
                pat = "@" names[i] "@"; val = ENVIRON["VCR_" names[i]]; res = ""
                while ((p = index(line, pat)) > 0) {
                    res = res substr(line, 1, p - 1) val
                    line = substr(line, p + length(pat))
                }
                line = res line
            }
            print line
        }' "$template" > "$out"
    for k in $names; do unset "VCR_$k"; done
    if grep -nE '@[A-Z][A-Z0-9_]*@' "$out" >&2; then
        vc_die "unresolved placeholder(s) in $out (from $template)"
    fi
}

# Replace Xcode-style build-setting references $(NAME) / ${NAME} in a file (used for the app's
# Info.plist and entitlements, which another work package authors for Xcode-style builds).
vc_expand_build_settings() {
    local file="$1"
    local team_prefix=""
    [[ -n "$DEVELOPMENT_TEAM" ]] && team_prefix="$DEVELOPMENT_TEAM."
    VCB_PRODUCT_BUNDLE_IDENTIFIER="$APP_BUNDLE_ID" \
    VCB_BUNDLE_ID_PREFIX="$BUNDLE_ID_PREFIX" \
    VCB_MARKETING_VERSION="$VERSION" \
    VCB_CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    VCB_EXECUTABLE_NAME="$APP_EXECUTABLE" \
    VCB_PRODUCT_NAME="$APP_NAME" \
    VCB_PRODUCT_MODULE_NAME="$APP_EXECUTABLE" \
    VCB_DEVELOPMENT_LANGUAGE="en" \
    VCB_PRODUCT_BUNDLE_PACKAGE_TYPE="APPL" \
    VCB_MACOSX_DEPLOYMENT_TARGET="13.0" \
    VCB_DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
    VCB_TeamIdentifierPrefix="$team_prefix" \
    VCB_AppIdentifierPrefix="$team_prefix" \
    VCB_VCHARGE_MACH_SERVICE="$MACH_SERVICE" \
    awk '
        BEGIN {
            n = 0
            for (k in ENVIRON) if (substr(k, 1, 4) == "VCB_") { n++; keys[n] = substr(k, 5) }
        }
        {
            line = $0
            for (i = 1; i <= n; i++) {
                val = ENVIRON["VCB_" keys[i]]
                for (form = 1; form <= 2; form++) {
                    pat = (form == 1) ? "$(" keys[i] ")" : "${" keys[i] "}"
                    res = ""
                    while ((p = index(line, pat)) > 0) {
                        res = res substr(line, 1, p - 1) val
                        line = substr(line, p + length(pat))
                    }
                    line = res line
                }
            }
            print line
        }' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
    if grep -nE '\$[({][A-Za-z_][A-Za-z0-9_:]*[)}]' "$file" >&2; then
        vc_warn "unexpanded build-setting reference(s) left in $file"
        return 1
    fi
    return 0
}
