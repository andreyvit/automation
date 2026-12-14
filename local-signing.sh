#!/bin/bash
# Optional one-time identity for repeat local builds. Does not add a trusted root.
set -euo pipefail
name="Automation local signing"
keychain="$HOME/Library/Keychains/login.keychain-db"
if ! security find-certificate -c "$name" "$keychain" >/dev/null 2>&1; then
    umask 077
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    cd "$work"
    cat > cert.cnf <<CONFIG
[req]
distinguished_name = dn
x509_extensions = usage
prompt = no
[dn]
CN = $name
[usage]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CONFIG
    /usr/bin/openssl req -newkey rsa:2048 -nodes -x509 -days 3650 -config cert.cnf -keyout key.pem -out cert.pem
    export TEMP_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
    /usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -name "$name" -out identity.p12 \
        -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -passout env:TEMP_PASSWORD
    security import identity.p12 -k "$keychain" -P "$TEMP_PASSWORD" -T /usr/bin/codesign
fi
