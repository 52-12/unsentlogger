#!/usr/bin/env bash
# Build UnsentLogger in the SCBuild WSL distro and copy the .deb back to Windows.
set -euo pipefail
SRC="${1:-/mnt/e/unsentlogger}"
BUILD=/root/build/UnsentLogger
mkdir -p "$BUILD"
rsync -a --delete --exclude .theos --exclude packages --exclude obj --exclude '*.deb' "$SRC"/ "$BUILD"/
# drvfs gives 777 dirs; dpkg-deb requires sane control dir permissions
chmod 755 "$BUILD/layout" "$BUILD/layout/DEBIAN" 2>/dev/null || true
chmod 644 "$BUILD/layout/DEBIAN/control" "$BUILD/layout/DEBIAN/postinst" "$BUILD/layout/DEBIAN/prerm" 2>/dev/null || true
cd "$BUILD"
export THEOS=/root/theos
export PATH="$THEOS/bin:$PATH"
make package FINALPACKAGE=1
mkdir -p "$SRC/packages"
cp -f packages/*.deb "$SRC/packages/" 2>/dev/null || true
ls -l packages
