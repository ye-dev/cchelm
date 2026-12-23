#!/bin/zsh
# Builds CCHelm.app from CCHelm.swift.
set -e
cd "${0:A:h}"

app=CCHelm.app
mkdir -p $app/Contents/MacOS $app/Contents/Resources
tmp=$(mktemp -d)
trap 'rm -rf $tmp' EXIT
# Universal: Apple Silicon and Intel.
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos13 CCHelm.swift -o $tmp/CCHelm-$arch
done
lipo -create $tmp/CCHelm-arm64 $tmp/CCHelm-x86_64 -output $app/Contents/MacOS/CCHelm

$app/Contents/MacOS/CCHelm --make-iconset $tmp/AppIcon.iconset
iconutil -c icns $tmp/AppIcon.iconset -o $app/Contents/Resources/AppIcon.icns
# Asset-catalog icon too (Assets.car + CFBundleIconName): Notification Center may ignore a bare .icns.
if xcrun -f actool >/dev/null 2>&1; then
  set=$tmp/Assets.xcassets/AppIcon.appiconset
  mkdir -p $set && cp $tmp/AppIcon.iconset/*.png $set/
  {
    echo '{"images":['
    for pt in 16 32 128 256 512; do
      echo "{\"idiom\":\"mac\",\"size\":\"${pt}x${pt}\",\"scale\":\"1x\",\"filename\":\"icon_${pt}x${pt}.png\"},"
      echo "{\"idiom\":\"mac\",\"size\":\"${pt}x${pt}\",\"scale\":\"2x\",\"filename\":\"icon_${pt}x${pt}@2x.png\"}$([[ $pt == 512 ]] || echo ,)"
    done
    echo '],"info":{"version":1,"author":"xcode"}}'
  } > $set/Contents.json
  xcrun actool --compile $app/Contents/Resources --platform macosx --minimum-deployment-target 13.0 \
    --app-icon AppIcon --output-partial-info-plist $tmp/partial.plist $tmp/Assets.xcassets >/dev/null
else
  echo "warning: actool not found; no Assets.car (notifications may show a blank icon)" >&2
fi

cat > $app/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.cc-helm</string>
  <key>CFBundleName</key><string>CCHelm</string>
  <key>CFBundleExecutable</key><string>CCHelm</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M%S)</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSAppleEventsUsageDescription</key><string>CCHelm selects the Terminal tab of the Claude session you click.</string>
</dict>
</plist>
EOF

# A stable identity keeps the Accessibility grant across rebuilds; ad-hoc pins it to one build.
id="CCHelm Local Signing"
if security find-identity -p codesigning | grep -q "\"$id\""; then
  codesign --force -s "$id" $app
  touch $app
else
  echo "warning: '$id' not found; signing ad-hoc (Accessibility must be re-granted after each rebuild)" >&2
  codesign --force -s - $app
fi
