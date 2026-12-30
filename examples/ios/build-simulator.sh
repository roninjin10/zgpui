#!/bin/bash
# Package the Zig application with the installed iOS Simulator SDK.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/zig-out/ios"
app="$out/ZGPUIIosExample.app"
sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
mkdir -p "$out"
stage="$(mktemp -d "$out/build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
# Build the host-side screenshot check before starting the simulator.
# A cold macOS SDK compile can stall when competing with the simulator.
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra examples/ios/pixels.m \
    -framework Foundation -framework ImageIO -framework CoreGraphics \
    -o "$stage/pixels"
bundle="$stage/ZGPUIIosExample.app"
mkdir "$bundle"
zig build ios-example -Dtarget=aarch64-ios.15.0-simulator -Doptimize=ReleaseSafe -j2 \
    --sysroot "$sdk" --prefix "$stage" --summary all
xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator \
    -isysroot "$sdk" -fobjc-arc -fblocks -Wall -Wextra \
    examples/ios/host.m examples/ios/editor.m "$stage/lib/libzgpui_ios_example.a" \
    -framework UIKit -framework Foundation -framework QuartzCore \
    -framework CoreFoundation -framework CoreText -framework CoreGraphics \
    -framework CoreVideo -framework Metal -framework Security \
    -framework ImageIO -framework UniformTypeIdentifiers -framework SafariServices \
    -o "$bundle/zgpui_ios_example"
cp examples/ios/app/Info.plist "$bundle/Info.plist"
plutil -lint "$bundle/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$bundle" "$app"
mv "$stage/pixels" "$out/pixels"
printf 'Built simulator app %s\n' "$app"
