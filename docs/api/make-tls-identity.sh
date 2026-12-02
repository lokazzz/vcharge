#!/bin/sh
# Generates a self-signed TLS identity for the VibeCharge HTTP API (PID §6.8).
#
#   make-tls-identity.sh <output-dir> [host-name]
#
# Writes into <output-dir> (created with mode 0700):
#   api-key.pem   private key (0600)
#   api-cert.pem  self-signed certificate (SAN: localhost, 127.0.0.1, ::1 and the optional host name)
#   api.p12       PKCS#12 bundle for the daemon (0600), encrypted with the passphrase below
# and prints the certificate's SHA-256 fingerprint (what `vcharge api cert` shows for pinning).
#
# Passphrase: taken from $VCHARGE_API_TLS_PASSPHRASE; if unset, a random one is generated and
# written to <output-dir>/api.p12.pass (0600). It is passed to openssl via the environment, never argv.
#
# The default host name is a placeholder; pass your Mac's Bonjour name (e.g. studio-mac.local).
# Uses /usr/bin/openssl (LibreSSL on macOS) and legacy PKCS#12 algorithms that SecPKCS12Import accepts
# on every supported macOS version. Never commit the generated files (see PID §14.1).
set -eu

OPENSSL=${OPENSSL:-/usr/bin/openssl}
out=${1:?usage: make-tls-identity.sh <output-dir> [host-name]}
host=${2:-studio-mac.local}

case $host in
    *[!A-Za-z0-9.-]*|'') echo "invalid host name: $host" >&2; exit 2 ;;
esac
[ -x "$OPENSSL" ] || { echo "openssl not found at $OPENSSL" >&2; exit 3; }

umask 077
mkdir -p "$out"
chmod 700 "$out"

if [ -z "${VCHARGE_API_TLS_PASSPHRASE:-}" ]; then
    VCHARGE_API_TLS_PASSPHRASE=$("$OPENSSL" rand -hex 24)
    printf '%s\n' "$VCHARGE_API_TLS_PASSPHRASE" > "$out/api.p12.pass"
    chmod 600 "$out/api.p12.pass"
fi
export VCHARGE_API_TLS_PASSPHRASE

conf="$out/.openssl.cnf"
cat > "$conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $host
O = VibeCharge local API
[ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:$host, DNS:localhost, IP:127.0.0.1, IP:::1
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -sha256 -days 825 \
    -keyout "$out/api-key.pem" -out "$out/api-cert.pem" -config "$conf" 2>/dev/null
rm -f "$conf"

"$OPENSSL" pkcs12 -export -inkey "$out/api-key.pem" -in "$out/api-cert.pem" \
    -name "VibeCharge API" -out "$out/api.p12" -passout env:VCHARGE_API_TLS_PASSPHRASE \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
chmod 600 "$out/api-key.pem" "$out/api.p12"

"$OPENSSL" x509 -in "$out/api-cert.pem" -noout -fingerprint -sha256 | sed 's/^.*=//'
