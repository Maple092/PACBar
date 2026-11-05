#!/bin/zsh
set -eu
root=${0:A:h}
bundle="$root/outputs/PAC菜单栏/PAC 管理.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$root/work/build/module-cache"
xcrun swiftc -swift-version 5 -O -target arm64-apple-macosx13.0 -module-cache-path "$root/work/build/module-cache" "$root/Sources/PACBar.swift" -o "$bundle/Contents/MacOS/PACBar" -framework Cocoa -framework Network -framework SystemConfiguration
xcrun swiftc -O -module-cache-path "$root/work/build/module-cache" "$root/Sources/GenerateIcons.swift" -o "$root/work/build/generate-icons"
"$root/work/build/generate-icons" "$root/Assets"
iconutil -c icns "$root/Assets/AppIcon.iconset" -o "$bundle/Contents/Resources/AppIcon.icns"
cp "$root/Assets/AppIcon.png" "$root/outputs/PAC菜单栏/应用图标.png"
cp "$root/outputs/PAC菜单栏/gpt-v2-http.pac" "$bundle/Contents/Resources/gpt-v2-http.pac"
/usr/libexec/PlistBuddy -c 'Clear dict' "$bundle/Contents/Info.plist" 2>/dev/null || true
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PACBar</string>
<key>CFBundleIdentifier</key><string>local.pacbar.manager</string>
<key>CFBundleName</key><string>PAC 管理</string>
<key>CFBundleDisplayName</key><string>PAC 管理</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.8.1</string>
<key>CFBundleVersion</key><string>11</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$bundle"
"$bundle/Contents/MacOS/PACBar" --self-test
