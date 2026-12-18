#!/usr/bin/env bash
# Sign an Android APK with the release keystore held in repository secrets.
#
#   usage: sign-android-apk.sh <input.apk> <output.apk>
#
# Environment (set these as repository secrets and pass them through `env:`):
#   ANDROID_KEYSTORE_BASE64    base64 of the keystore file (.jks or .p12)
#   ANDROID_KEYSTORE_PASSWORD  keystore password
#   ANDROID_KEY_ALIAS          key alias (optional when the keystore holds one key)
#   ANDROID_KEY_PASSWORD       key password (optional; defaults to the keystore password)
#
# With no ANDROID_KEYSTORE_BASE64 the input is copied to the output unchanged and
# a warning is raised, so a repository without the secrets still produces a build.
# Any existing signature (for example the per-runner debug key) is replaced.
set -euo pipefail

usage="usage: sign-android-apk.sh <input.apk> <output.apk>"
in="${1:?$usage}"
out="${2:?$usage}"

if [ ! -f "$in" ]; then
  echo "::error::APK to sign not found: $in"
  exit 1
fi
mkdir -p "$(dirname "$out")"

if [ -z "${ANDROID_KEYSTORE_BASE64:-}" ]; then
  echo "::warning::ANDROID_KEYSTORE_BASE64 is not set, so $(basename "$out") was NOT signed with the release key. It keeps whatever signature the build gave it (a throwaway debug key, or none), so it cannot update an earlier install."
  [ "$in" -ef "$out" ] || cp "$in" "$out"
  exit 0
fi
if [ -z "${ANDROID_KEYSTORE_PASSWORD:-}" ]; then
  echo "::error::ANDROID_KEYSTORE_BASE64 is set but ANDROID_KEYSTORE_PASSWORD is not."
  exit 1
fi
export ANDROID_KEYSTORE_PASSWORD
export ANDROID_KEY_PASSWORD="${ANDROID_KEY_PASSWORD:-$ANDROID_KEYSTORE_PASSWORD}"

# apksigner and zipalign live in the SDK build-tools directory, which is not on PATH.
find_tool() {
  local name="$1" sdk dir
  if command -v "$name" >/dev/null 2>&1; then
    command -v "$name"
    return 0
  fi
  for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}"; do
    if [ -z "$sdk" ] || [ ! -d "$sdk/build-tools" ]; then
      continue
    fi
    # shellcheck disable=SC2012  # version directories only; sort -V picks the newest
    dir="$(ls -d "$sdk"/build-tools/*/ 2>/dev/null | sort -V | tail -n 1)"
    if [ -n "$dir" ] && [ -x "${dir}${name}" ]; then
      echo "${dir}${name}"
      return 0
    fi
  done
  echo "::error::$name not found on PATH or under ANDROID_HOME/build-tools." >&2
  return 1
}
apksigner="$(find_tool apksigner)"
zipalign="$(find_tool zipalign)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

printf '%s' "$ANDROID_KEYSTORE_BASE64" | tr -d '[:space:]' | base64 --decode > "$work/release.keystore"

# Alignment has to happen before signing. Gradle output is already aligned, and
# re-aligning it could undo 16 KB native-library alignment, so only align when needed.
if "$zipalign" -c 4 "$in" >/dev/null 2>&1; then
  cp "$in" "$work/aligned.apk"
else
  "$zipalign" -f -p 4 "$in" "$work/aligned.apk"
fi

sign_args=(sign --ks "$work/release.keystore"
           --ks-pass env:ANDROID_KEYSTORE_PASSWORD
           --key-pass env:ANDROID_KEY_PASSWORD)
if [ -n "${ANDROID_KEY_ALIAS:-}" ]; then
  sign_args+=(--ks-key-alias "$ANDROID_KEY_ALIAS")
fi
"$apksigner" "${sign_args[@]}" --out "$work/signed.apk" "$work/aligned.apk"

certs="$("$apksigner" verify --print-certs "$work/signed.apk")"
digest="$(printf '%s\n' "$certs" | sed -n 's/^Signer #1 certificate SHA-256 digest: //p')"
mv -f "$work/signed.apk" "$out"

echo "Signed $(basename "$out") with the release key (certificate SHA-256: $digest)"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "Signed \`$(basename "$out")\` with the release key. Certificate SHA-256: \`$digest\`" >> "$GITHUB_STEP_SUMMARY"
fi
