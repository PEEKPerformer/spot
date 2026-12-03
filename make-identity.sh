#!/bin/zsh
# Create the local self-signed code-signing identity that build.sh uses.
#
# macOS ties privacy grants (Input Monitoring, Accessibility, Screen Recording) to the
# app's signature. An ad-hoc signature changes on every build, so each rebuild would ask
# for all three again. A fixed identity keeps them. The identity lives in its own keychain
# under signing/, which is not committed: it is worthless to anyone else and trusted by
# nothing.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p signing
kc="$PWD/signing/spot-signing.keychain-db"
[[ -f "$kc" ]] && { echo "signing identity already exists"; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/req.cnf" <<'CNF'
[req]
distinguished_name=dn
x509_extensions=ext
[dn]
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Spot Local Code Signing" \
  -config "$tmp/req.cnf" -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/id.p12" -passout pass:spot
security create-keychain -p spot "$kc"
security set-keychain-settings "$kc"
security unlock-keychain -p spot "$kc"
security import "$tmp/id.p12" -k "$kc" -P spot -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k spot "$kc" >/dev/null
echo "created $kc"
