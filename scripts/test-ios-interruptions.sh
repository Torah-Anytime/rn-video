#!/bin/bash
# Run from the repo root with an app's prebuilt React Native + Hermes pods
# and a booted iOS simulator. No app install or media fixture is needed.
set -euo pipefail
pods=$(cd "${1:?Usage: $0 /path/to/ios/Pods [simulator-udid]}" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
target="$(uname -m)-apple-ios16.0-simulator"
slice=ios-arm64_x86_64-simulator
frameworks=()
for framework in \
  "$pods/React-Core-prebuilt/React.xcframework" \
  "$pods/ReactNativeDependencies/framework/packages/react-native/ReactNativeDependencies.xcframework" \
  "$pods/hermes-engine/destroot/Library/Frameworks/universal/hermesvm.xcframework"
do
  frameworks+=(-F "$framework/$slice" -Xlinker -rpath -Xlinker "$framework/$slice")
done

sources=()
while IFS= read -r -d '' source; do
  sources+=("$source")
done < <(find ios/Video -name '*.swift' -print0)

xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -fobjc-arc -fmodules \
  -I "$pods/Headers/Public/React-Core" -c ios/Video/RCTVideoSwiftLog/RCTVideoSwiftLog.m -o "$out/log.o"
xcrun --sdk iphonesimulator swiftc -target "$target" -sdk "$sdk" -whole-module-optimization \
  -Xcc "-fmodule-map-file=$pods/Target Support Files/React-Core-prebuilt/React-use-frameworks.modulemap" \
  -I "$pods/Headers/Public/React-Core" -I "$pods/Headers/Public/Yoga" -I "$pods/Headers/Public" \
  -I ios/Video/RCTVideoSwiftLog -import-objc-header ios/Video/RCTVideo-Bridging-Header.h \
  -framework React "${frameworks[@]}" "$out/log.o" "${sources[@]}" \
  scripts/ios-interruptions/main.swift -o "$out/interruptions"
xcrun simctl spawn "${2:-booted}" "$out/interruptions"
