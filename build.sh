#!/bin/bash
# Builds the package and moves it to ~/Downloads, e.g. com.michaelmelita1.nativeaod_1.0.2_iphoneos-arm64.deb.
#   ./build.sh                 release, rootless
#   ./build.sh rootful         release, rootful (iphoneos-arm)
#   ./build.sh debug [N]       debug log build (version <control version>~debugN, default 1); add "rootful" for rootful
#   add "arm64" to build only arm64 (iPhone X / XS / 11 Pro are fine with arm64e too; Linux toolchains may lack arm64e)
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-$HOME/theos}"
args=(); debug=0; n=1
for a in "$@"; do
	case "$a" in
		rootful) args+=(ROOTFUL=1) ;;
		arm64) args+=(ARCHS=arm64) ;;
		debug) debug=1 ;;
		[0-9]*) n="$a" ;;
	esac
done
# dpkg-deb needs everything readable by everyone (files copied in can arrive as 700 / 600).
chmod -R u+rwX,go+rX,go-w . 2>/dev/null || true
chmod 755 layout/DEBIAN/postinst
if [ $debug = 1 ]; then
	cp control control.release
	trap 'mv -f control.release control' EXIT
	sed -i.bak -E "s/^(Version: .*)$/\1~debug$n/" control
	# The debug Settings page (prefs/) needs PreferenceLoader.
	sed -i.bak -E "s/^(Depends: .*)$/\1, preferenceloader/" control
	rm -f control.bak
	args+=(DEBUG_LOG=1)
fi
make clean package "${args[@]}"
deb=$(ls -t packages/com.michaelmelita1.nativeaod_*.deb | head -1)
mkdir -p "$HOME/Downloads" && mv -f "$deb" "$HOME/Downloads/"
echo "==> $HOME/Downloads/$(basename "$deb")"
make clean >/dev/null
