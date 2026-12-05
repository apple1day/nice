#!/usr/bin/env bash
set -euo pipefail
ios15_root="$(cd "$(dirname "$0")" && pwd)"
if [ "$(uname -s)" != Darwin ]; then
  echo 'App 图标准备需要安装 Xcode 的 Mac。' >&2
  exit 1
fi
# Keep the approved artwork shared with the full app. Pin the host SDK because
# Xcode invokes this script with SDKROOT set to the iPhoneOS SDK during a build.
icon_host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
env -u SDKROOT -u SDK_DIR xcrun --sdk macosx swift -sdk "$icon_host_sdk" \
  "$ios15_root/../ios/tools/render_app_icon.swift" \
  "$ios15_root/../ios/Branding/nice-logo.webp" \
  "$ios15_root/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
