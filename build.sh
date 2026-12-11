#!/bin/bash
# Builds the release package and moves it to ~/Downloads, e.g. com.michaelmelita1.nativeaod_1.0.0_iphoneos-arm64.deb.
#   ./build.sh           rootless
#   ./build.sh rootful   rootful (iphoneos-arm)
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-$HOME/theos}"
# dpkg-deb needs everything readable by everyone (files copied in can arrive as 700 / 600).
chmod -R u+rwX,go+rX,go-w . 2>/dev/null || true
chmod 755 layout/DEBIAN/postinst
if [ "$1" = "rootful" ]; then make clean package ROOTFUL=1; else make clean package; fi
deb=$(ls -t packages/com.michaelmelita1.nativeaod_*.deb | head -1)
mkdir -p "$HOME/Downloads" && mv -f "$deb" "$HOME/Downloads/"
echo "==> $HOME/Downloads/$(basename "$deb")"
make clean >/dev/null
