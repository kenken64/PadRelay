#!/bin/sh
# Build the native macOS receiver UI.
#
# Usage:
#   ./macos/build.sh
#   ARCHS="arm64 x86_64" ./macos/build.sh
#   SIGNING_IDENTITY="Apple Development: ... (TEAMID)" \
#   PROVISIONING_PROFILE="/path/profile.provisionprofile" ./macos/build.sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
build="$here/build"
app="$build/PadRelay.app"
sdk=$(xcrun --show-sdk-path)
swiftui_macros="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
plugin_args=""
if [ -f "$swiftui_macros" ]; then
    plugin_args="-load-plugin-library $swiftui_macros"
fi
archs=${ARCHS:-$(uname -m)}
if [ "$archs" = "universal" ]; then
    archs="arm64 x86_64"
fi

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

npm --prefix "$here/preview" ci --no-audit --no-fund
npm --prefix "$here/preview" run build
resources="$app/Contents/Resources"
mkdir -p "$resources/Preview" "$resources/Characters"
cp "$here/preview/index.html" "$here/preview/style.css" "$build/preview/scene.js" "$resources/Preview/"
arena="$here/../server/assets/flower-fruit-mountain"
cp "$arena/clouded-panorama.jpg" "$resources/Preview/"
sips -Z 2048 "$arena/arena-ground.jpg" --out "$resources/Preview/arena-ground.jpg" >/dev/null
cp "$here/preview/node_modules/three/LICENSE" "$resources/Preview/three-LICENSE.txt"
cp "$here/../server/assets/"*.glb "$resources/Characters/"

set -- "$here"/PadRelayReceiver/*.swift
for arch in $archs; do
    out="$build/padrelay-receiver-$arch"
    echo "Compiling $arch..."
    swiftc \
        -swift-version 5 \
        -parse-as-library \
        -O \
        -target "$arch-apple-macosx13.0" \
        -sdk "$sdk" \
        -framework SwiftUI \
        -framework WebKit \
        -framework AppKit \
        -framework Network \
        -framework IOKit \
        $plugin_args \
        -o "$out" \
        "$@"
done

case "$archs" in
    *" "*)
        lipo -create "$build"/padrelay-receiver-* -output "$app/Contents/MacOS/padrelay-receiver"
        ;;
    *)
        cp "$build/padrelay-receiver-$archs" "$app/Contents/MacOS/padrelay-receiver"
        ;;
esac

cp "$here/Info.plist" "$app/Contents/Info.plist"
printf 'APPL????' > "$app/Contents/PkgInfo"
plutil -lint "$app/Contents/Info.plist" > /dev/null
chmod 755 "$app/Contents/MacOS/padrelay-receiver"

if [ -n "${SIGNING_IDENTITY:-}" ]; then
    : "${PROVISIONING_PROFILE:?Set PROVISIONING_PROFILE with SIGNING_IDENTITY.}"
    sh "$here/sign-macos.sh" "$app" "$PROVISIONING_PROFILE" "$SIGNING_IDENTITY"
else
    codesign --force --sign - "$app" > /dev/null 2>&1
    codesign --verify --strict "$app"
    echo "Built unsigned (ad-hoc) app: $app"
    echo "It runs in Monitor mode. Set SIGNING_IDENTITY and PROVISIONING_PROFILE for gamepad output."
fi

echo "Open it with: open \"$app\""
