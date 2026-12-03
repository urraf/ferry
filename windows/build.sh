#!/usr/bin/env bash
# Builds Ferry for Windows from macOS or Linux into windows/dist/:
#   Ferry-1.1-windows-setup.exe            NSIS installer, x64 (also runs on ARM64 Windows via emulation)
#   Ferry-1.1-windows-arm64-setup.exe      NSIS installer, native ARM64
#   Ferry-1.1-windows-portable.zip         Ferry.exe (x64) + notes, no install
#   Ferry-1.1-windows-arm64-portable.zip   Ferry.exe (ARM64) + notes
#   SHA256SUMS.txt
#
# Needs: .NET 10 SDK (dotnet on PATH or ~/.dotnet), makensis (brew install makensis), zip.
# Options: --skip-tests   don't run the unit tests first
#          --icons        regenerate Ferry.App/Assets/ferry.ico + installer bitmaps (tools/IconGen)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

VERSION="1.1.0"
SHORT="1.1"
DIST="$HERE/dist"
WORK="$HERE/.build"
RUN_TESTS=1
ICONS=0
for a in "$@"; do
  case "$a" in
    --skip-tests) RUN_TESTS=0 ;;
    --icons) ICONS=1 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 AVALONIA_TELEMETRY_OPTOUT=1
if command -v dotnet >/dev/null 2>&1; then DOTNET="$(command -v dotnet)"
elif [ -x "$HOME/.dotnet/dotnet" ]; then DOTNET="$HOME/.dotnet/dotnet"; export DOTNET_ROOT="$HOME/.dotnet"
else echo "error: .NET 10 SDK not found (install it or put dotnet on PATH)" >&2; exit 1; fi
command -v makensis >/dev/null || { echo "error: makensis not found (brew install makensis)" >&2; exit 1; }
command -v zip >/dev/null || { echo "error: zip not found" >&2; exit 1; }
echo "dotnet $("$DOTNET" --version), $(makensis -VERSION)"

if [ "$ICONS" = 1 ]; then
  echo "==> icons"
  tmp="$WORK/icons"; rm -rf "$tmp"; mkdir -p "$tmp"
  "$DOTNET" run --project tools/IconGen -c Release -- "$tmp"
  cp "$tmp/ferry.ico" "$tmp/ferry.png" "$tmp/tray.png" Ferry.App/Assets/
  cp "$tmp/nsis-welcome.bmp" "$tmp/nsis-header.bmp" installer/
fi

if [ "$RUN_TESTS" = 1 ]; then
  echo "==> tests"
  "$DOTNET" test Ferry.Tests/Ferry.Tests.csproj -c Release --nologo -v q
fi

rm -rf "$DIST" "$WORK/publish"
mkdir -p "$DIST"

for ARCH in x64 arm64; do
  echo "==> publish win-$ARCH"
  OUT="$WORK/publish/$ARCH"
  "$DOTNET" publish Ferry.App/Ferry.App.csproj -c Release -r "win-$ARCH" --self-contained true \
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
    -p:EnableCompressionInSingleFile=true -p:DebugType=none -p:DebugSymbols=false \
    -p:Version="$VERSION" -o "$OUT" --nologo -v q
  ls -l "$OUT/Ferry.exe"

  if [ "$ARCH" = x64 ]; then SUFFIX=""; else SUFFIX="-arm64"; fi

  echo "==> installer ($ARCH)"
  (cd installer && makensis -V2 -DARCH="$ARCH" -DVERSION="$VERSION" -DSRCDIR="$OUT" \
     -DOUTFILE="$DIST/Ferry-$SHORT-windows$SUFFIX-setup.exe" ferry.nsi)

  echo "==> portable zip ($ARCH)"
  PZ="$WORK/portable-$ARCH"; rm -rf "$PZ"; mkdir -p "$PZ/Ferry"
  cp "$OUT/Ferry.exe" "$PZ/Ferry/"
  cat > "$PZ/Ferry/Read me.txt" <<EOF
Ferry $VERSION for Windows ($ARCH), portable

Double-click Ferry.exe. Nothing is installed; settings live in %APPDATA%\\Ferry and
received files go to Downloads\\Ferry.

When Windows asks whether Ferry may communicate on networks, tick BOTH "Private" and
"Public" and click Allow, otherwise phones and Macs can't send to this PC (sending from
this PC still works). The installer version (Ferry-$SHORT-windows$SUFFIX-setup.exe) adds
the firewall rule for you, plus Start menu, "Send to" and right-click "Send with Ferry".

If SmartScreen says "Windows protected your PC", click More info, then Run anyway.
EOF
  # CRLF for Notepad on older Windows
  sed -i.bak 's/$/\r/' "$PZ/Ferry/Read me.txt" && rm "$PZ/Ferry/Read me.txt.bak"
  (cd "$PZ" && zip -X -q -r "$DIST/Ferry-$SHORT-windows$SUFFIX-portable.zip" Ferry)
done

(cd "$DIST" && shasum -a 256 *.exe *.zip > SHA256SUMS.txt)
rm -rf "$WORK"
echo "==> done"
ls -l "$DIST"
