#!/bin/bash
# =============================================================================
# Build KeyboardStatusExt (third-party keyboard toolbar + diagnostics) and merge
# it into the vendor KeyboardStatus 1.4.48 deb.
#
# Run from Windows Git Bash:
#   MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu-22.04 -- bash /mnt/d/WorkBudy/iOS-Tweaks/KeyboardStatusEnhance/build.sh
# =============================================================================
set -u

export THEOS="$HOME/theos"
export PATH="$THEOS/bin:$PATH"

SRC="$(cd "$(dirname "$0")" && pwd)"
DST="$HOME/keyboardstatus_ext_build"
TC19="$HOME/tc19/linux/iphone/bin"
ORIG="${ORIG_DEB:-$SRC/vendor/com.wacljcr.keyboardstatus_1.4.48_iphoneos-arm64.deb}"
if [ -z "${OUT_DEB:-}" ]; then
    if [ -d "$SRC/../release" ]; then OUT="$SRC/../release/com.wacljcr.keyboardstatus_1.4.48-3_iphoneos-arm64.deb"
    else OUT="$SRC/out/com.wacljcr.keyboardstatus_1.4.48-3_iphoneos-arm64.deb"; fi
else
    OUT="$OUT_DEB"
fi

die() { echo "!! $*"; exit 1; }
[ -x "$TC19/clang" ] || die "clang19 missing: $TC19/clang"
[ -f "$ORIG" ] || die "vendor deb missing: $ORIG"

rm -rf "$DST"; mkdir -p "$DST"
cp -r "$SRC"/. "$DST"/
rm -rf "$DST/.git" "$DST/packages" "$DST/.theos"
find "$DST" -type f \( -name "*.m" -o -name "*.h" -o -name "*.plist" -o -name "*.sh" -o -name "Makefile" -o -name "control" \) \
    -exec sed -i 's/\r$//' {} \; 2>/dev/null

cd "$DST" || die "cannot cd $DST"
echo "=== clean ==="
make clean >/dev/null 2>&1 || true
rm -rf packages .theos

echo "=== compile KeyboardStatusExt (clang19, arm64+arm64e, rootless) ==="
if ! make package FINALPACKAGE=1 \
    THEOS_PACKAGE_INSTALL_PREFIX=/var/jb \
    TARGET_CC="$TC19/clang" TARGET_CXX="$TC19/clang++" TARGET_LD="$TC19/clang++" \
    TARGET_CODESIGN="$TC19/ldid" 2>&1 | tail -80; then
    die "compile failed"
fi

EXT_DEB=$(ls -1t packages/*.deb 2>/dev/null | head -1)
[ -n "$EXT_DEB" ] || die "no ext deb generated"
echo "ext deb: $EXT_DEB"

rm -rf "$DST/ext_repack"; mkdir -p "$DST/ext_repack"
dpkg-deb -R "$EXT_DEB" "$DST/ext_repack" || die "extract ext deb failed"

DLREL="var/jb/Library/MobileSubstrate/DynamicLibraries"
EXT_DYLIB="$DST/ext_repack/$DLREL/KeyboardStatusExt.dylib"
EXT_PLIST="$DST/ext_repack/$DLREL/KeyboardStatusExt.plist"
[ -f "$EXT_DYLIB" ] || die "missing $EXT_DYLIB"
[ -f "$EXT_PLIST" ] || die "missing $EXT_PLIST"

echo "=== PAC patch + audit + sign ext dylib ==="
python3 "$DST/tools/patch_arm64e.py" "$EXT_DYLIB" || die "patch_arm64e failed"
python3 "$DST/tools/assert_pac.py" "$EXT_DYLIB" || die "assert_pac failed"
"$TC19/ldid" -S "$EXT_DYLIB" || die "ldid failed"
chmod 755 "$EXT_DYLIB"
chmod 644 "$EXT_PLIST"

echo "=== merge into original deb ==="
rm -rf "$DST/final_repack"
dpkg-deb -R "$ORIG" "$DST/final_repack" || die "extract original deb failed"
cp "$EXT_DYLIB" "$DST/final_repack/$DLREL/KeyboardStatusExt.dylib" || die "copy ext dylib failed"
cp "$EXT_PLIST" "$DST/final_repack/$DLREL/KeyboardStatusExt.plist" || die "copy ext plist failed"
chmod 755 "$DST/final_repack/$DLREL/KeyboardStatusExt.dylib"
chmod 644 "$DST/final_repack/$DLREL/KeyboardStatusExt.plist"

python3 - "$DST/final_repack/DEBIAN/control" <<'PY'
import sys
p = sys.argv[1]
t = open(p, encoding='utf-8').read()
if 'Version: 1.4.48\n' in t:
    t = t.replace('Version: 1.4.48\n', 'Version: 1.4.48-3\n', 1)
open(p, 'w', encoding='utf-8', newline='\n').write(t)
PY

find "$DST/final_repack/var/jb" -type d -exec chmod 755 {} +
find "$DST/final_repack/var/jb" -type f ! -name "KeyboardStatus.dylib" ! -name "KeyboardStatusPrefs" ! -name "KeyboardStatusExt.dylib" -exec chmod 644 {} +

mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
dpkg-deb -b -Zxz "$DST/final_repack" "$OUT" || die "dpkg-deb -b failed"

echo "=== output ==="
ls -lh "$OUT"
dpkg-deb -I "$OUT" | head -40
dpkg-deb -c "$OUT" | grep -E 'KeyboardStatus|control' | head -20
