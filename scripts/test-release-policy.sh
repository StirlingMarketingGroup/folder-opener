#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VALIDATOR="${REPO_ROOT}/scripts/validate-release-tag.sh"
MACOS_SCRIPT="${REPO_ROOT}/scripts/build-macos-release.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_pass() {
  local name="$1"
  shift
  if ! "$@" >"${TMP}/out.log" 2>&1; then
    cat "${TMP}/out.log" >&2
    fail "$name"
  fi
  echo "PASS: $name"
}

assert_fail() {
  local name="$1"
  shift
  if "$@" >"${TMP}/out.log" 2>&1; then
    cat "${TMP}/out.log" >&2
    fail "$name"
  fi
  echo "PASS: $name"
}

run_validator() {
  : > "${TMP}/gh_output"
  (
    cd "$GIT_REPO"
    env -i \
      PATH="$PATH" \
      GITHUB_EVENT_NAME=workflow_run \
      GITHUB_REF=refs/heads/master \
      GITHUB_SHA="$MASTER_COMMIT" \
      GITHUB_REPOSITORY=StirlingMarketingGroup/folder-opener \
      GITHUB_OUTPUT="${TMP}/gh_output" \
      WORKFLOW_RUN_EVENT=push \
      WORKFLOW_RUN_CONCLUSION=success \
      WORKFLOW_RUN_PATH=.github/workflows/release-tag.yml \
      WORKFLOW_RUN_REPO=StirlingMarketingGroup/folder-opener \
      WORKFLOW_RUN_HEAD_REPO=StirlingMarketingGroup/folder-opener \
      WORKFLOW_RUN_HEAD_BRANCH=v1.2.3 \
      WORKFLOW_RUN_HEAD_SHA="$MASTER_COMMIT" \
      "$@" \
      bash "$VALIDATOR"
  )
}

run_verify_tag() {
  local tag="$1"
  local sha="$2"
  (
    cd "$GIT_REPO"
    env -i \
      PATH="$PATH" \
      RELEASE_TAG="$tag" \
      GITHUB_SHA="$sha" \
      bash "$VALIDATOR" --verify-tag
  )
}

run_macos() {
  rm -rf "$OUT_DIR" "$RUNNER_TMP"/* "$TRACE_FILE"
  (
    cd "$REPO_ROOT"
    env -i \
      PATH="${FAKEBIN}:${PATH}" \
      RUNNER_TEMP="$RUNNER_TMP" \
      OUTPUT_DIR="$OUT_DIR" \
      FAKE_TRACE="$TRACE_FILE" \
      HDIUTIL_RETRY_SLEEP=0 \
      RELEASE_TAG=v1.2.3 \
      APPLE_CERTIFICATE="$CERT_B64" \
      APPLE_CERTIFICATE_PASSWORD=secret-cert-pw \
      APPLE_SIGNING_IDENTITY="Developer ID Application: Example (TEAMID1234)" \
      APPLE_ID=release@example.com \
      APPLE_PASSWORD=secret-app-pw \
      APPLE_TEAM_ID=TEAMID1234 \
      "$@" \
      bash "$MACOS_SCRIPT"
  )
}

GIT_REPO="${TMP}/repo"
mkdir -p "$GIT_REPO"
git -C "$GIT_REPO" init -q -b master
git -C "$GIT_REPO" config user.name "Test"
git -C "$GIT_REPO" config user.email "test@example.com"
git -C "$GIT_REPO" config commit.gpgsign false
git -C "$GIT_REPO" config tag.gpgsign false
git -C "$GIT_REPO" config core.hooksPath /dev/null

git -C "$GIT_REPO" commit -q --allow-empty -m first
OLD_COMMIT="$(git -C "$GIT_REPO" rev-parse HEAD)"
git -C "$GIT_REPO" tag v1.0.0 "$OLD_COMMIT"

git -C "$GIT_REPO" commit -q --allow-empty -m second
MASTER_COMMIT="$(git -C "$GIT_REPO" rev-parse HEAD)"
git -C "$GIT_REPO" tag v1.2.3 "$MASTER_COMMIT"
git -C "$GIT_REPO" tag -a v0.10.0 -m annotated "$MASTER_COMMIT"
git -C "$GIT_REPO" tag v01.2.3 "$MASTER_COMMIT"
git -C "$GIT_REPO" tag v1.2.3-rc1 "$MASTER_COMMIT"

assert_pass "lightweight v1.2.3 on master" run_validator
grep -Fxq "release_tag=v1.2.3" "${TMP}/gh_output" || fail "missing release_tag output"

assert_pass "annotated v0.10.0 on master" run_validator WORKFLOW_RUN_HEAD_BRANCH=v0.10.0
grep -Fxq "release_tag=v0.10.0" "${TMP}/gh_output" || fail "missing annotated output"

for bad in \
  "GITHUB_SHA=" \
  "GITHUB_REPOSITORY=" \
  "WORKFLOW_RUN_HEAD_BRANCH=v01.2.3" \
  "WORKFLOW_RUN_HEAD_BRANCH=v1.2.3-rc1" \
  "WORKFLOW_RUN_HEAD_BRANCH=1.2.3" \
  "WORKFLOW_RUN_HEAD_BRANCH=v1.2.3;id" \
  "GITHUB_REF=refs/heads/feature" \
  "GITHUB_EVENT_NAME=push" \
  "WORKFLOW_RUN_EVENT=workflow_dispatch" \
  "WORKFLOW_RUN_CONCLUSION=failure" \
  "WORKFLOW_RUN_PATH=.github/workflows/other.yml" \
  "WORKFLOW_RUN_REPO=evil/folder-opener" \
  "WORKFLOW_RUN_HEAD_REPO=evil/folder-opener" \
  "WORKFLOW_RUN_HEAD_SHA=${OLD_COMMIT}" \
  "WORKFLOW_RUN_HEAD_BRANCH=v1.0.0" \
  "WORKFLOW_RUN_HEAD_BRANCH=v9.9.9"; do
  assert_fail "validator rejects ${bad}" run_validator "$bad"
done

assert_pass "verify-tag accepts matching tag" run_verify_tag v1.2.3 "$MASTER_COMMIT"
assert_fail "verify-tag rejects moved tag" run_verify_tag v1.0.0 "$MASTER_COMMIT"
assert_fail "verify-tag rejects missing GITHUB_SHA" run_verify_tag v1.2.3 ""

CERT_B64="$(printf 'SECRET_P12_PAYLOAD' | base64 | tr -d '\n')"
RUNNER_TMP="${TMP}/runner-temp"
OUT_DIR="${TMP}/dist"
TRACE_FILE="${TMP}/trace.log"
mkdir -p "$RUNNER_TMP"

FAKEBIN="${TMP}/fakebin"
mkdir -p "$FAKEBIN"

cat > "${FAKEBIN}/go" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
for var in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID; do
  if [ -n "${!var+x}" ]; then
    echo "leaked ${var} to go build" >&2
    exit 1
  fi
done
[ -n "${FAKE_TRACE:-}" ] && echo "go" >> "$FAKE_TRACE"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then
    printf 'BIN' > "$2"
    exit 0
  fi
  shift
done
exit 1
EOF

cat > "${FAKEBIN}/lipo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-output" ]; then
    printf 'UNI' > "$2"
    exit 0
  fi
  shift
done
exit 1
EOF

cat > "${FAKEBIN}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url=""
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    https://*)
      url="$1"
      shift
      ;;
    *)
      shift
      ;;
  esac
done
if [ "$url" != "https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer" ]; then
  echo "unexpected CA download URL: ${url}" >&2
  exit 1
fi
printf 'CA' > "$out"
EOF

cat > "${FAKEBIN}/security" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
shift || true
case "$cmd" in
  list-keychains)
    echo '    "/fake/login.keychain-db"'
    ;;
  import)
    [ -n "${FAKE_TRACE:-}" ] && echo "security-import" >> "$FAKE_TRACE"
    if [[ "$*" == *"DeveloperIDG2CA.cer"* ]]; then
      [ "${FAKE_CA_IMPORT_FAIL:-0}" = "1" ] && exit 1
      exit 0
    fi
    if [[ "$*" == *"pkcs12"* ]]; then
      if [[ " $* " == *" -A "* ]]; then
        echo "unexpected -A flag on pkcs12 import" >&2
        exit 1
      fi
      if [[ " $* " != *" -T /usr/bin/codesign "* ]]; then
        echo "missing -T /usr/bin/codesign on pkcs12 import" >&2
        exit 1
      fi
      [ "${FAKE_IMPORT_FAIL:-0}" = "1" ] && exit 1
      exit 0
    fi
    ;;
  find-identity)
    if [ "${FAKE_NO_IDENTITY:-0}" = "1" ]; then
      echo "0 valid identities found"
    else
      echo '1) ABC "Developer ID Application: Example (TEAMID1234)"'
    fi
    ;;
esac
EOF

cat > "${FAKEBIN}/codesign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "--force" ]; then
  if [[ " $* " != *" --options runtime "* ]] || [[ " $* " != *" --timestamp "* ]]; then
    echo "missing --options runtime or --timestamp" >&2
    exit 1
  fi
  exit 0
fi

if [ "${1:-}" = "--verify" ]; then
  if [[ " $* " != *" --deep "* ]] || [[ " $* " != *" --strict "* ]]; then
    echo "missing --deep or --strict on codesign --verify" >&2
    exit 1
  fi

  req=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "-R" ]; then
      req="$2"
      shift 2
    else
      shift
    fi
  done

  expected_prefix='=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "'
  if [[ "$req" != "${expected_prefix}"*\" ]]; then
    echo "unexpected codesign requirement: ${req}" >&2
    exit 1
  fi

  [ "${FAKE_VERIFY_FAIL:-0}" = "1" ] && exit 1
  [ "${FAKE_SIG_ADHOC:-0}" = "1" ] && exit 1

  signed_team="${FAKE_SIG_TEAM:-TEAMID1234}"
  if [ "$req" != "${expected_prefix}${signed_team}\"" ]; then
    echo "team mismatch: signed=${signed_team}, req=${req}" >&2
    exit 1
  fi
  exit 0
fi

echo "unexpected codesign invocation: $*" >&2
exit 1
EOF

cat > "${FAKEBIN}/hdiutil" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'DMG' > "${!#}"
EOF

cat > "${FAKEBIN}/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  notarytool)
    printf '{"id":"sub-1","status":"%s"}\n' "${FAKE_NOTARY_STATUS:-Accepted}"
    ;;
  stapler)
    case "${2:-}" in
      staple)
        [ "${FAKE_STAPLE_FAIL:-0}" = "1" ] && exit 1
        exit 0
        ;;
      validate)
        [ "${FAKE_STAPLE_VALIDATE_FAIL:-0}" = "1" ] && exit 1
        exit 0
        ;;
      *)
        exit 1
        ;;
    esac
    ;;
  *)
    exit 1
    ;;
esac
EOF

chmod +x "${FAKEBIN}"/*

assert_pass "macos script succeeds with valid signing + Accepted notarization" run_macos
[ -s "${OUT_DIR}/folder-opener_1.2.3_macos_universal.dmg" ] || fail "missing universal dmg"
[ -z "$(find "$RUNNER_TMP" -name '*.p12')" ] || fail "temp p12 leaked"

first_event="$(head -n 1 "$TRACE_FILE")"
[ "$first_event" = "go" ] || fail "expected go build before keychain import, saw: ${first_event}"

for secret in "$CERT_B64" SECRET_P12_PAYLOAD secret-cert-pw secret-app-pw; do
  if grep -Fq "$secret" "${TMP}/out.log"; then
    fail "secret leaked in log"
  fi
done

for var in \
  APPLE_CERTIFICATE \
  APPLE_CERTIFICATE_PASSWORD \
  APPLE_SIGNING_IDENTITY \
  APPLE_ID \
  APPLE_PASSWORD \
  APPLE_TEAM_ID; do
  assert_fail "rejects missing ${var}" run_macos "${var}="
done

for bad in \
  "APPLE_SIGNING_IDENTITY=-" \
  "APPLE_TEAM_ID=bad" \
  "APPLE_CERTIFICATE=!!!bad!!!" \
  "FAKE_CA_IMPORT_FAIL=1" \
  "FAKE_IMPORT_FAIL=1" \
  "FAKE_NO_IDENTITY=1" \
  "FAKE_SIG_ADHOC=1" \
  "FAKE_SIG_TEAM=WRONGTEAM9" \
  "FAKE_VERIFY_FAIL=1" \
  "FAKE_NOTARY_STATUS=Invalid" \
  "FAKE_NOTARY_STATUS=Rejected" \
  "FAKE_STAPLE_FAIL=1" \
  "FAKE_STAPLE_VALIDATE_FAIL=1"; do
  assert_fail "rejects ${bad}" run_macos "$bad"
  [ -z "$(find "$RUNNER_TMP" -name '*.p12')" ] || fail "temp p12 leaked after ${bad}"
done

echo "All offline release policy tests passed."
