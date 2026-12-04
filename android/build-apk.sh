#!/usr/bin/env bash
# Build and validate one APK channel. Existing installations keep their identity.
set -euo pipefail
if [[ -n "${NICE_MOBILE_STORE_FILE:-}" && "$NICE_MOBILE_STORE_FILE" != /* ]]; then
  export NICE_MOBILE_STORE_FILE="$PWD/$NICE_MOBILE_STORE_FILE"
fi
cd -- "$(dirname -- "$0")"

channel=${1:-preview}
[[ $# -le 1 ]] || { echo 'Usage: ./build-apk.sh [preview|downloads|mobile]' >&2; exit 1; }
gradle_args=(--stacktrace)
package_args=(package --channel "$channel")
case "$channel" in
  preview)
    tasks=(:app:assembleDebug :app:testDebugUnitTest)
    apk=app/build/outputs/apk/debug/app-debug.apk
    ;;
  downloads|mobile)
    [[ -n "${NICE_MOBILE_STORE_FILE:-}" && -n "${NICE_MOBILE_STORE_PASS:-}" ]] || {
      echo 'A compatible update needs the original NICE_MOBILE_STORE_FILE and NICE_MOBILE_STORE_PASS.' >&2
      echo 'For a separate preview installation, use: ./build-apk.sh preview' >&2
      exit 1
    }
    if [[ "$channel" == downloads ]]; then
      gradle_args+=(-PstandaloneDownloads)
      package_args+=(--previous-apk releases/1.3.12/NiceVideos-Android-1.3.12.apk)
    else
      package_args+=(--previous-apk NiceVideos-Mobile.apk)
    fi
    tasks=(:app:assembleMobile :app:testMobileUnitTest)
    apk=app/build/outputs/apk/mobile/app-mobile.apk
    ;;
  *) echo 'Usage: ./build-apk.sh [preview|downloads|mobile]' >&2; exit 1 ;;
esac

version=$(python3 tools/apk_release.py version | awk -F= '$1 == "VERSION_NAME" {print $2}')
[[ -n "$version" ]]
./gradlew "${gradle_args[@]}" "${tasks[@]}"
output="app/build/distributions/$version-$channel"
python3 tools/apk_release.py "${package_args[@]}" --apk "$apk" --output-dir "$output"
printf '\nVerified APK, release.json and SHA256SUMS: %s/%s\n' "$PWD" "$output"
