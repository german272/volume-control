#!/bin/bash
# Builds VolumeMixer.app into ./build. `./build.sh install` also copies it to /Applications and launches it.
set -euo pipefail
cd "$(dirname "$0")"

# Stable local code signature. macOS ties privacy permissions (Accessibility, Screen Recording…)
# to the signature; an ad-hoc one changes with every build, so permissions would get lost.
# A self-signed identity in its own keychain (~/.local-codesign, shared by all pet projects)
# keeps them across rebuilds. Falls back to ad-hoc signing if anything goes wrong.
sign_app() {
  local app="$1"
  local dir="$HOME/.local-codesign"
  local kc="$dir/signing.keychain-db"
  local name="Local Pet Projects Signing"
  local pass="local-codesign"
  if [ ! -f "$kc" ]; then
    echo "==> Creating local signing identity in $kc"
    mkdir -p "$dir"
    local tmp; tmp="$(mktemp -d)"
    cat > "$tmp/cert.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$name
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -days 7300 \
      -config "$tmp/cert.cnf" >/dev/null 2>&1 &&
    { openssl pkcs12 -export -legacy -out "$tmp/id.p12" -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -passout pass:"$pass" 2>/dev/null ||
      openssl pkcs12 -export -out "$tmp/id.p12" -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -passout pass:"$pass"; } &&
    security create-keychain -p "$pass" "$kc" &&
    security set-keychain-settings "$kc" &&
    security import "$tmp/id.p12" -k "$kc" -P "$pass" -T /usr/bin/codesign >/dev/null &&
    security set-key-partition-list -S apple-tool:,apple: -s -k "$pass" "$kc" >/dev/null
    rm -rf "$tmp"
  fi
  if security unlock-keychain -p "$pass" "$kc" 2>/dev/null &&
     codesign --force --keychain "$kc" --sign "$name" "$app" 2>/dev/null; then
    echo "Signed with \"$name\""
  else
    echo "warning: local signing identity unavailable, signing ad-hoc (permissions may reset after rebuild)" >&2
    codesign --force --sign - "$app"
  fi
}

swift build -c release
BIN="$(swift build -c release --show-bin-path)/VolumeMixer"

APP=build/VolumeMixer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VolumeMixer"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [ ! -f build/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

sign_app "$APP"
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  pkill -x VolumeMixer 2>/dev/null || true
  sleep 0.5
  rm -rf /Applications/VolumeMixer.app
  cp -R "$APP" /Applications/
  open /Applications/VolumeMixer.app
  echo "Installed to /Applications and launched"
fi
