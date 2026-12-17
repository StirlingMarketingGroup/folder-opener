#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

die() {
  echo "::error::$*" >&2
  exit 1
}

VERSION="${RELEASE_TAG:-}"
tag_re='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$VERSION" != *$'\n'* && "$VERSION" =~ $tag_re ]] || die "Invalid RELEASE_TAG"
FILE_VERSION="${VERSION#v}"

APPLE_SECRET_VARS=(
  APPLE_CERTIFICATE
  APPLE_CERTIFICATE_PASSWORD
  APPLE_SIGNING_IDENTITY
  APPLE_ID
  APPLE_PASSWORD
  APPLE_TEAM_ID
)

missing=()
for var in "${APPLE_SECRET_VARS[@]}"; do
  val="${!var:-}"
  [ -n "${val//[[:space:]]/}" ] || missing+=("$var")
done
[ "${#missing[@]}" -eq 0 ] || die "Missing required macOS signing/notarization secrets: ${missing[*]}"

[[ "$APPLE_SIGNING_IDENTITY" == "Developer ID Application: "* ]] \
  || die "Set APPLE_SIGNING_IDENTITY to the full Developer ID Application name"
team_re='^[A-Z0-9]{10}$'
[[ "$APPLE_TEAM_ID" =~ $team_re ]] || die "Invalid APPLE_TEAM_ID"

# Keep Apple secrets out of child process environments (go build, lipo, etc.)
export -n "${APPLE_SECRET_VARS[@]}"

WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/folder-opener-macos.XXXXXX")"
KEYCHAIN_PATH="${WORK_DIR}/app-signing.keychain-db"
P12_PATH="${WORK_DIR}/certificate.p12"
NOTARY_JSON="${WORK_DIR}/notary.json"
KEYCHAIN_CREATED=0
ORIGINAL_KEYCHAINS=()

cleanup() {
  if [ "$KEYCHAIN_CREATED" -eq 1 ]; then
    security list-keychains -d user -s "${ORIGINAL_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

LD="-s -w -X main.version=${VERSION}"
CGO_ENABLED=1 GOOS=darwin GOARCH=amd64 go build -trimpath -ldflags "$LD" -o "${WORK_DIR}/folder-opener-amd64" .
CGO_ENABLED=1 GOOS=darwin GOARCH=arm64 go build -trimpath -ldflags "$LD" -o "${WORK_DIR}/folder-opener-arm64" .
lipo -create -output "${WORK_DIR}/folder-opener" "${WORK_DIR}/folder-opener-amd64" "${WORK_DIR}/folder-opener-arm64"

APP="${WORK_DIR}/Folder Opener.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "${WORK_DIR}/folder-opener" "$APP/Contents/MacOS/folder-opener"
cp assets/icon.icns "$APP/Contents/Resources/icon.icns"
sed "s/__VERSION__/${FILE_VERSION}/g" packaging/macos/Info.plist > "$APP/Contents/Info.plist"

KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"
while IFS= read -r line; do
  keychain="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
  [ -n "$keychain" ] && ORIGINAL_KEYCHAINS+=("$keychain")
done < <(security list-keychains -d user)
[ "${#ORIGINAL_KEYCHAINS[@]}" -gt 0 ] || die "Cannot read the user keychain list"

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"
KEYCHAIN_CREATED=1
security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"

curl -fsSL "https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer" -o "${WORK_DIR}/DeveloperIDG2CA.cer"
security import "${WORK_DIR}/DeveloperIDG2CA.cer" -k "$KEYCHAIN_PATH" -T /usr/bin/codesign >/dev/null

printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > "$P12_PATH" 2>/dev/null && [ -s "$P12_PATH" ] \
  || die "Failed to decode APPLE_CERTIFICATE"
security import "$P12_PATH" -P "$APPLE_CERTIFICATE_PASSWORD" -f pkcs12 -k "$KEYCHAIN_PATH" -T /usr/bin/codesign >/dev/null \
  || die "Failed to import APPLE_CERTIFICATE into temporary keychain"
rm -f "$P12_PATH"

security list-keychains -d user -s "$KEYCHAIN_PATH" "${ORIGINAL_KEYCHAINS[@]}"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null

IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN_PATH")"
! printf '%s\n' "$IDENTITIES" | grep -q '0 valid identities found' \
  && printf '%s\n' "$IDENTITIES" | grep -q 'Developer ID Application:' \
  || die "No valid Developer ID Application identity found in temporary keychain"

SIGN_REQ="=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"${APPLE_TEAM_ID}\""

echo "Signing macOS app bundle with Developer ID..."
codesign --force --options runtime --timestamp --keychain "$KEYCHAIN_PATH" --sign "$APPLE_SIGNING_IDENTITY" "$APP"
codesign --verify --deep --strict -R "$SIGN_REQ" "$APP"

OUT_DIR="${OUTPUT_DIR:-dist}"
mkdir -p "$OUT_DIR"
DMG="${OUT_DIR}/folder-opener_${FILE_VERSION}_macos_universal.dmg"
STAGING="${WORK_DIR}/staging"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

created=0
for attempt in 1 2 3; do
  rm -f "$DMG"
  if hdiutil create -volname "Folder Opener" -srcfolder "$STAGING" -ov -format UDZO "$DMG"; then
    created=1
    break
  fi
  [ "$attempt" -lt 3 ] && sleep "${HDIUTIL_RETRY_SLEEP:-10}"
done
[ "$created" -eq 1 ] || die "Failed to create DMG after 3 attempts"

echo "Submitting ${DMG} for Apple notarization..."
xcrun notarytool submit "$DMG" --apple-id "$APPLE_ID" --password "$APPLE_PASSWORD" --team-id "$APPLE_TEAM_ID" \
  --wait --output-format json > "$NOTARY_JSON"
NOTARY_STATUS="$(jq -r '.status // empty' "$NOTARY_JSON" 2>/dev/null || true)"
[ "$NOTARY_STATUS" = "Accepted" ] \
  || die "Apple notarization not accepted (status=${NOTARY_STATUS:-empty}, id=$(jq -r '.id // "unknown"' "$NOTARY_JSON" 2>/dev/null || echo unknown))"

xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
[ -s "$DMG" ] || die "Final DMG is missing or empty"
echo "Verified signed, notarized, and stapled macOS DMG: ${DMG}"
