#!/bin/bash
# Build KeyboardStatusQQ standalone dylib + carrier deb.
# Run: MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu-22.04 -- bash /mnt/d/WorkBudy/iOS-Tweaks/KeyboardStatusQQ/build.sh
set -u
export THEOS="$HOME/theos"
export PATH="$THEOS/bin:$PATH"

SRC="$(cd "$(dirname "$0")" && pwd)"
DST="$HOME/keyboardstatus_qq_build"
TC19="$HOME/tc19/linux/iphone/bin"
if [ -d "$SRC/../release" ]; then DEFAULT_OUT_DIR="$SRC/../release"; else DEFAULT_OUT_DIR="$SRC/out"; fi
OUT_DEB="${OUT_DEB:-$DEFAULT_OUT_DIR/com.wacljcr.keyboardstatus.qq_0.1.1_iphoneos-arm64.deb}"
OUT_DYLIB="${OUT_DYLIB:-$DEFAULT_OUT_DIR/KeyboardStatusQQ.dylib}"

die() { echo "!! $*"; exit 1; }
[ -x "$TC19/clang" ] || die "clang19 missing"

rm -rf "$DST"; mkdir -p "$DST"
cp -r "$SRC"/. "$DST"/
rm -rf "$DST/.git" "$DST/packages" "$DST/.theos"
find "$DST" -type f \( -name "*.m" -o -name "*.h" -o -name "*.plist" -o -name "*.sh" -o -name "Makefile" -o -name "control" \) -exec sed -i 's/\r$//' {} \; 2>/dev/null

cd "$DST" || die "cd failed"
make clean >/dev/null 2>&1 || true
echo "=== build KeyboardStatusQQ (library, arm64+arm64e) ==="
if ! make FINALPACKAGE=1 \
    TARGET_CC="$TC19/clang" TARGET_CXX="$TC19/clang++" TARGET_LD="$TC19/clang++" \
    TARGET_CODESIGN="$TC19/ldid" 2>&1 | tail -100; then
    die "build failed"
fi

echo "=== built dylib candidates ==="
find "$DST" -type f -name "KeyboardStatusQQ.dylib" -printf '%p %s\n' | head -20
DYLIB="$DST/.theos/obj/KeyboardStatusQQ.dylib"
[ -f "$DYLIB" ] || DYLIB=$(find "$DST/.theos/obj" -maxdepth 1 -type f -name "KeyboardStatusQQ.dylib" | head -1)
[ -n "$DYLIB" ] || die "no merged dylib produced"
echo "PICK: $DYLIB"
python3 - "$DYLIB" <<'PY'
import struct,sys
p=sys.argv[1]; d=open(p,'rb').read()
print('magic',hex(struct.unpack_from('>I',d,0)[0]),'size',len(d))
if struct.unpack_from('>I',d,0)[0]==0xCAFEBABE:
 n=struct.unpack_from('>I',d,4)[0]
 for i in range(n):
  ct,sub,off,sz,al=struct.unpack_from('>IIIII',d,8+i*20)
  print(' slice',i,hex(ct),hex(sub),hex(off),hex(sz))
PY

echo "=== PAC patch + audit + sign ==="
python3 "$DST/tools/patch_arm64e.py" "$DYLIB" || die "patch_arm64e failed"
python3 "$DST/tools/assert_pac.py" "$DYLIB" || die "assert_pac failed"
"$TC19/ldid" -S "$DYLIB" || die "ldid failed"

echo "=== carrier package ==="
CARRIER="$DST/carrier"
cp -f "$DYLIB" "$CARRIER/usr/lib/KeyboardStatusQQ/KeyboardStatusQQ.dylib" || die "copy dylib failed"
chmod 755 "$CARRIER/DEBIAN/postinst"
chmod 644 "$CARRIER/DEBIAN/control" "$CARRIER/usr/lib/KeyboardStatusQQ/KeyboardStatusQQ.dylib" "$CARRIER/usr/lib/KeyboardStatusQQ/README.txt"
chmod 755 "$CARRIER/usr/lib/KeyboardStatusQQ"
mkdir -p "$(dirname "$OUT_DEB")" "$(dirname "$OUT_DYLIB")"
rm -f "$OUT_DEB" "$OUT_DYLIB"
cp -f "$DYLIB" "$OUT_DYLIB"
chmod 755 "$OUT_DYLIB"
dpkg-deb -b -Zxz "$CARRIER" "$OUT_DEB" || die "dpkg-deb failed"
echo "=== outputs ==="
ls -lh "$OUT_DEB" "$OUT_DYLIB"
dpkg-deb -I "$OUT_DEB" | head -25
dpkg-deb -c "$OUT_DEB" | head -15
