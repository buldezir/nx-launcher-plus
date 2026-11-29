#!/bin/zsh
# Creates a local, self-signed code-signing identity in its own keychain (once). Signing every build with it keeps
# the app's designated requirement stable, so macOS privacy permissions (Screen Recording, Accessibility, Local
# Network) survive rebuilds — an ad-hoc signature changes with every build and looks like a new app to TCC.
set -euo pipefail
NAME="NX Launcher+ Local Signing"
DIR="$HOME/Library/Application Support/NXLauncherPlus/signing"
KC="$HOME/Library/Keychains/nxlauncherplus-signing.keychain-db"
mkdir -p "$DIR"; chmod 700 "$DIR"

if [[ ! -f "$DIR/keychain-password" ]]; then
  openssl rand -hex 24 > "$DIR/keychain-password"; chmod 600 "$DIR/keychain-password"
fi
PW=$(<"$DIR/keychain-password")

if [[ ! -f "$KC" ]]; then
  security create-keychain -p "$PW" "$KC"
  security set-keychain-settings "$KC"          # no auto-lock
fi
security unlock-keychain -p "$PW" "$KC"

if ! security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then
  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 7300 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:"$PW" -name "$NAME"
  security import "$TMP/id.p12" -k "$KC" -P "$PW" -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null
  echo "created signing identity \"$NAME\"" >&2
  # a new certificate is a new app to macOS: grants made to builds signed before still show as allowed, but do not apply
  echo "warning: a new signing certificate: macOS permissions given to earlier builds no longer apply. Reset them with" >&2
  echo "  tccutil reset Accessibility app.nxlauncherplus; tccutil reset ScreenCapture app.nxlauncherplus" >&2
  echo "and allow them again for this build (and replace any older copy, e.g. in /Applications)." >&2
fi
echo "$KC"
