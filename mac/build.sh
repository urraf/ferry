#!/bin/bash
# Builds Ferry.app (release, universal arm64 + x86_64) into mac/build/Ferry.app and ad-hoc signs it.
#   ./build.sh           build
#   ./build.sh install   build, then copy to /Applications (or ~/Applications)
#   ./build.sh dmg       build, then make mac/build/Ferry-<version>.dmg (designed Finder window)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$HERE"

APP="$HERE/build/Ferry.app"
CONFIG=release
ARCHS=(--arch arm64 --arch x86_64)
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$HERE/Resources/Info.plist")"

echo "==> swift build -c $CONFIG (universal: arm64 + x86_64)"
if swift build -c "$CONFIG" "${ARCHS[@]}" --product Ferry; then
    BIN_DIR="$(swift build -c "$CONFIG" "${ARCHS[@]}" --show-bin-path)"
    FERRY_BIN="$BIN_DIR/Ferry"
else
    # Fallback: build each architecture separately and glue them together with lipo.
    echo "==> multi-arch build failed; building per-arch and using lipo"
    for t in arm64-apple-macosx14.0 x86_64-apple-macosx14.0; do
        swift build -c "$CONFIG" --triple "$t" --product Ferry
    done
    mkdir -p "$HERE/build"
    FERRY_BIN="$HERE/build/Ferry.universal"
    lipo -create \
        "$(swift build -c "$CONFIG" --triple arm64-apple-macosx14.0 --show-bin-path)/Ferry" \
        "$(swift build -c "$CONFIG" --triple x86_64-apple-macosx14.0 --show-bin-path)/Ferry" \
        -output "$FERRY_BIN"
fi
# Build-time helpers only need to run here (host arch).
swift build -c "$CONFIG" --product IconGen
swift build -c "$CONFIG" --product DMGArt
HOST_BIN="$(swift build -c "$CONFIG" --show-bin-path)"

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$FERRY_BIN" "$APP/Contents/MacOS/Ferry"
cp "$HERE/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
echo "    archs: $(lipo -archs "$APP/Contents/MacOS/Ferry")"

# Shared sounds (same files as Android).
for s in ferry_incoming ferry_done; do
    if [[ -f "$ROOT/assets/sounds/$s.wav" ]]; then
        cp "$ROOT/assets/sounds/$s.wav" "$APP/Contents/Resources/"
    else
        echo "    warning: $ROOT/assets/sounds/$s.wav not found (falling back to a system sound)"
    fi
done
# Android app, if it has been built — offered under Help → Share Ferry with a Friend.
APK="$ROOT/android/app/build/outputs/apk/release/app-release.apk"
if [[ -f "$APK" ]]; then
    cp "$APK" "$APP/Contents/Resources/Ferry.apk"
    echo "    bundled Android app ($(du -h "$APK" | cut -f1 | tr -d ' '))"
fi

echo "==> generating app icon"
ICONSET="$HERE/build/AppIcon.iconset"
rm -rf "$ICONSET"
"$HOST_BIN/IconGen" "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

echo "==> signing (ad-hoc)"
codesign --force --deep -s - "$APP"
codesign --verify --deep "$APP"
echo "Built $APP ($VERSION)"

if [[ "${1:-}" == "install" ]]; then
    DEST=/Applications
    if [[ ! -w "$DEST" ]]; then
        DEST="$HOME/Applications"
        mkdir -p "$DEST"
    fi
    if pgrep -xq Ferry; then
        osascript -e 'quit app "Ferry"' >/dev/null 2>&1 || true
        sleep 1
    fi
    rm -rf "$DEST/Ferry.app"
    cp -R "$APP" "$DEST/Ferry.app"
    # Register with Launch Services so Open With / Services pick it up.
    LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    [[ -x "$LSREG" ]] && "$LSREG" -f "$DEST/Ferry.app" >/dev/null 2>&1 || true
    /System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
    echo "Installed to $DEST/Ferry.app"
fi

if [[ "${1:-}" == "dmg" ]]; then
    DMG="$HERE/build/Ferry-$VERSION.dmg"
    VOLNAME="Ferry $VERSION"
    STAGE="$HERE/build/dmg-stage"
    RW="$HERE/build/Ferry-rw.dmg"
    echo "==> staging DMG contents"
    rm -rf "$STAGE" "$RW" "$DMG"
    mkdir -p "$STAGE/.background"
    cp -R "$APP" "$STAGE/Ferry.app"
    ln -s /Applications "$STAGE/Applications"
    cat > "$STAGE/How to open.txt" <<'TXT'
How to install and open Ferry
=============================

1. Drag Ferry to Applications.

2. Open Applications, right-click Ferry → Open → Open.
   (Ferry isn't from the App Store and isn't notarized, so macOS asks once.)

3. macOS 15 or later: if it is still blocked, try to open it once, then go to
   System Settings → Privacy & Security, scroll down and click "Open Anyway".

4. Click Allow for "Local Network" and for incoming connections — without
   that Ferry can't see your phone.

Your phone needs the Ferry Android app on the same Wi-Fi (or the Mac joins
the phone's hotspot). In Ferry: Help → Share Ferry with a Friend… explains
how to install it on Android.
TXT
    ART="$HERE/build/dmg-art"
    rm -rf "$ART"
    POS="$("$HOST_BIN/DMGArt" "$ART")"   # "appX appY appsX appsY txtX txtY" (icon centres)
    read -r AX AY BX BY TX TY <<<"$POS"
    tiffutil -cathidpicheck "$ART/background.png" "$ART/background@2x.png" -out "$STAGE/.background/background.tiff" >/dev/null
    SIZE_MB=$(( $(du -sm "$STAGE" | cut -f1) + 20 ))

    echo "==> creating read-write image"
    hdiutil create -quiet -srcfolder "$STAGE" -volname "$VOLNAME" -fs HFS+ -format UDRW -size "${SIZE_MB}m" "$RW"
    MNT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
    echo "    mounted at $MNT"
    # Finder layout: background, icon positions, no toolbar/sidebar, 128 pt icons.
    LAYOUT_OK=1
    if ! osascript <<OSA
tell application "Finder"
    tell disk "$VOLNAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        try
            set sidebar width of container window to 0
        end try
        set the bounds of container window to {200, 120, 860, 568}
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 112
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "Ferry.app" of container window to {$AX, $AY}
        set position of item "Applications" of container window to {$BX, $BY}
        set position of item "How to open.txt" of container window to {$TX, $TY}
        update without registering applications
        delay 1
        close
        open
        delay 1
        -- Finder may resize the window while applying the view options: set the size last.
        set the bounds of container window to {200, 120, 860, 568}
        delay 1
        close
        open
        delay 1
        set b to bounds of container window
        close
        log "window bounds: " & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b)
    end tell
end tell
OSA
    then
        LAYOUT_OK=0
        echo "    warning: Finder layout step failed (headless?) — the DMG still contains 'How to open.txt'"
    fi
    # Hide the background folder; make the volume open its window on mount.
    SetFile -a V "$MNT/.background" 2>/dev/null || chflags hidden "$MNT/.background" || true
    bless --folder "$MNT" --openfolder "$MNT" 2>/dev/null || true
    sync
    hdiutil detach -quiet "$MNT" || { sleep 2; hdiutil detach -force -quiet "$MNT"; }

    echo "==> compressing (UDZO)"
    hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG"
    rm -f "$RW"
    rm -rf "$STAGE" "$ART"
    echo "Built $DMG (Finder layout: $([[ $LAYOUT_OK == 1 ]] && echo yes || echo 'no — fallback'))"
fi
