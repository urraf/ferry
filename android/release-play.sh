#!/usr/bin/env bash
# Builds the signed Google Play bundle (play flavor, release) with the upload key.
#
# The keystore lives outside the repo at ~/.ferry-signing/ferry-upload.jks and its password only in the
# macOS Keychain (service "ferry-android-upload", account "ferry-upload"). The password is exported to
# this one Gradle run and never written to disk or printed.
#
# Usage:  android/release-play.sh            -> builds and copies to ~/Desktop/Ferry-share/play/
#         FERRY_PLAY_OUT=/some/dir android/release-play.sh
set -euo pipefail

cd "$(dirname "$0")"

export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"
KEYSTORE="${FERRY_UPLOAD_STORE_FILE:-$HOME/.ferry-signing/ferry-upload.jks}"
OUT_DIR="${FERRY_PLAY_OUT:-$HOME/Desktop/Ferry-share/play}"

if [[ ! -f "$KEYSTORE" ]]; then
  echo "error: upload keystore not found at $KEYSTORE" >&2
  exit 1
fi

if [[ -z "${FERRY_UPLOAD_STORE_PASSWORD:-}" ]]; then
  if ! FERRY_UPLOAD_STORE_PASSWORD="$(security find-generic-password -a ferry-upload -s ferry-android-upload -w 2>/dev/null)"; then
    echo "error: no Keychain item (service ferry-android-upload, account ferry-upload)" >&2
    exit 1
  fi
fi
export FERRY_UPLOAD_STORE_PASSWORD
export FERRY_UPLOAD_STORE_FILE="$KEYSTORE"
export FERRY_UPLOAD_KEY_ALIAS="${FERRY_UPLOAD_KEY_ALIAS:-upload}"

# --no-daemon: the password is not left behind in a long-lived daemon environment.
./gradlew --no-daemon --no-configuration-cache bundlePlayRelease
unset FERRY_UPLOAD_STORE_PASSWORD

AAB="app/build/outputs/bundle/playRelease/app-play-release.aab"
VERSION_NAME="$(sed -n 's/.*versionName = "\(.*\)".*/\1/p' app/build.gradle.kts | head -1)"

echo "Verifying signature..."
VERIFY="$("$JAVA_HOME/bin/jarsigner" -verify "$AAB" 2>&1 || true)"
if [[ "$VERIFY" == *"jar verified"* ]]; then echo "jarsigner: jar verified"; else echo "$VERIFY" >&2; echo "error: AAB signature did not verify" >&2; exit 1; fi
"$JAVA_HOME/bin/keytool" -printcert -jarfile "$AAB" | grep -E "Owner|SHA256:" | head -2

mkdir -p "$OUT_DIR"
cp "$AAB" "$OUT_DIR/Ferry-$VERSION_NAME-play.aab"
echo "Done: $OUT_DIR/Ferry-$VERSION_NAME-play.aab"
