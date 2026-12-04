#!/bin/bash
# Builds universal (Apple Silicon + Intel) binaries and the installer package.
#   ./build.sh            -> dist/CP1025-macOS-Driver-<version>.pkg
# Requires Xcode Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-1.0.0}"
MIN_MACOS=13.0
ID=io.github.cp1025-macos-driver
ARCHS=(-arch arm64 -arch x86_64)
B=build

# Signing: set these to your identities (see README "Signing and notarization").
# Without them the build is ad-hoc signed and the installer is unsigned.
APP_SIGN="${APP_SIGN:-}"          # e.g. "Developer ID Application: Name (TEAMID)"
PKG_SIGN="${PKG_SIGN:-}"          # e.g. "Developer ID Installer: Name (TEAMID)"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"  # notarytool keychain profile name
sign() {
  if [ -n "$APP_SIGN" ]; then
    codesign --force --options runtime --timestamp --sign "$APP_SIGN" "$@"
  else
    codesign --force --sign - "$@"
  fi
}
rm -rf "$B" dist
mkdir -p "$B/bin" dist

echo "==> foo2zjs"
cc "${ARCHS[@]}" -mmacosx-version-min=$MIN_MACOS -O2 -w -o "$B/bin/foo2zjs" \
   third_party/foo2zjs/foo2zjs.c third_party/foo2zjs/jbig.c third_party/foo2zjs/jbig_ar.c

echo "==> rastertozjs"
cc "${ARCHS[@]}" -mmacosx-version-min=$MIN_MACOS -O2 -Wall -Wno-deprecated-declarations \
   -o "$B/bin/rastertozjs" driver/rastertozjs.c -lcups

echo "==> ledmquery"
cc "${ARCHS[@]}" -mmacosx-version-min=$MIN_MACOS -O2 -Wall -Wno-deprecated-declarations \
   -o "$B/bin/ledmquery" app/ledmquery.c -framework IOKit -framework CoreFoundation

echo "==> Printer Status.app"
for a in arm64 x86_64; do
  swiftc -O -parse-as-library -target $a-apple-macos$MIN_MACOS \
         -o "$B/PrinterStatus-$a" app/PrinterStatus.swift
done
APP="$B/root-app/Applications/Printer Status.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/PrinterStatus" "$B/PrinterStatus-arm64" "$B/PrinterStatus-x86_64"
cp "$B/bin/ledmquery" "$APP/Contents/MacOS/ledmquery"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@MIN_MACOS@/$MIN_MACOS/g" app/Info.plist > "$APP/Contents/Info.plist"
sign "$APP/Contents/MacOS/ledmquery"
sign "$APP"

echo "==> driver payload"
DRV="$B/root-driver/Library/Printers"
mkdir -p "$DRV/foo2zjs" "$DRV/PPDs/Contents/Resources"
install -m 755 "$B/bin/foo2zjs" "$B/bin/rastertozjs" installer/uninstall.sh "$DRV/foo2zjs/"
install -m 644 LICENSE "$DRV/foo2zjs/LICENSE"
install -m 644 driver/HP-LaserJet-CP1025-foo2zjs.ppd "$DRV/PPDs/Contents/Resources/"
sign "$DRV/foo2zjs/foo2zjs" "$DRV/foo2zjs/rastertozjs"
chmod 755 installer/scripts/*

echo "==> packages"
pkgbuild --root "$B/root-driver" --install-location / --scripts installer/scripts \
         --identifier "$ID.driver" --version "$VERSION" --ownership recommended \
         "$B/driver.pkg"
pkgbuild --analyze --root "$B/root-app" "$B/app-components.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$B/app-components.plist"
pkgbuild --root "$B/root-app" --install-location / --component-plist "$B/app-components.plist" \
         --identifier "$ID.app" --version "$VERSION" --ownership recommended \
         "$B/app.pkg"

sed -e "s/@VERSION@/$VERSION/g" -e "s/@MIN_MACOS@/$MIN_MACOS/g" -e "s/@ID@/$ID/g" \
    installer/Distribution.xml > "$B/Distribution.xml"
mkdir -p "$B/resources"
cp installer/resources/* "$B/resources/"
cp LICENSE "$B/resources/LICENSE.txt"
PKG="dist/CP1025-macOS-Driver-$VERSION.pkg"
productbuild --distribution "$B/Distribution.xml" --package-path "$B" \
             --resources "$B/resources" ${PKG_SIGN:+--sign "$PKG_SIGN" --timestamp} "$PKG"

if [ -n "$PKG_SIGN" ] && [ -n "$NOTARY_PROFILE" ]; then
  echo "==> notarizing (this can take a few minutes)"
  xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$PKG"
  spctl --assess --type install -vv "$PKG"
fi

(cd dist && shasum -a 256 *.pkg > SHA256SUMS.txt)
echo
echo "Built: dist/CP1025-macOS-Driver-$VERSION.pkg"
cat dist/SHA256SUMS.txt
