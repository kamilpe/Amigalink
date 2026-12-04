#!/bin/sh

TARGET="build_distributed/Amigalink_bundle-1.0.dmg"

export PATH=~/amiga-toolchain/bin:$PATH
rm -Rf build_distributed
mkdir -p build_distributed/dmg_storage

# Amiga application
make
mv Amigalink build_distributed/dmg_storage

# MacOS application
xcodebuild archive -project Amigalink.xcodeproj -scheme Amigalink -configuration Release -archivePath build_distributed/build.xcarchive
mv build_distributed/build.xcarchive/Products/Applications/Amigalink.app build_distributed/dmg_storage

# Create readme.txt
echo "Copy Amigalink to the amiga device, and run it before starting host Amigalink app" > build_distributed/dmg_storage/readme.txt

# Create package
ln -s /Applications build_distributed/dmg_storage/Applications 
hdiutil create -volname Amigalink -srcfolder build_distributed/dmg_storage -ov -format UDZO $TARGET

# Set icon
swift -e '
import AppKit
let iconPath = "Sources/AppIcon.icns"
let targetPath = "build_distributed/Amigalink_bundle-1.0.dmg"
guard let icon = NSImage(contentsOfFile: iconPath) else {
    fputs("Nie udało się wczytać ikony\n", stderr)
    exit(1)
}
let ok = NSWorkspace.shared.setIcon(icon, forFile: targetPath, options: [])
exit(ok ? 0 : 1)
'

