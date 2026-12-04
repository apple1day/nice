#!/usr/bin/env bash
# This acceptance check installs apps only on a disposable CI emulator.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${GITHUB_ACTIONS:-}" == true && "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || {
  echo 'This installation test requires a disposable GitHub Actions emulator.' >&2
  exit 2
}
: "${BUILD_KIND:?}" "${MOBILE_ID:?}" "${MOBILE_APK:?}" "${TEST_VARIANT:?}" "${VERSION_NAME:?}" "${VERSION_CODE:?}"
[[ -s "$MOBILE_APK" ]]
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
adb shell settings put system screen_off_timeout 1800000
diagnose() {
  adb shell dumpsys window windows > "$RUNNER_TEMP/nice-ui-state.txt" || true
  adb exec-out screencap -p > "$RUNNER_TEMP/nice-ui-state.png" || true
  adb logcat -d -t 150 'AndroidRuntime:E' '*:S' >> "$RUNNER_TEMP/nice-ui-state.txt" || true
}
trap diagnose ERR

shopt -s nullglob
test_apks=(app/build/outputs/apk/androidTest/"$TEST_VARIANT"/*.apk)
[[ ${#test_apks[@]} -eq 1 ]]
runner="$MOBILE_ID.test/androidx.test.runner.AndroidJUnitRunner"
instrument() {
  local classes="$1" output="$2"
  shift 2
  adb shell am instrument -w -r -e class "$classes" "$@" "$runner" | tr -d '\r' | tee "$output"
  grep -Eq '^OK \([1-9][0-9]* tests?\)' "$output"
}

if [[ "$BUILD_KIND" == preview ]]; then
  adb install -r "$MOBILE_APK"
  adb install -t -r "${test_apks[0]}"
  printf 'Preview build: no claim of an upgrade from a mobile/downloads installation.\n' > "$RUNNER_TEMP/owner-upgrade-test.txt"
else
  : "${PREVIOUS_APK:?}"
  [[ "$BUILD_KIND" == mobile || "$BUILD_KIND" == downloads ]]
  [[ -s "$PREVIOUS_APK" ]]
  # Use the real distributed predecessor unchanged. Re-signing it would conceal a bad update key.
  adb install "$PREVIOUS_APK"
  adb install -t -r "${test_apks[0]}"
  token="upgrade-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-$RANDOM"
  instrument 'com.anxiong.nicevideos.UpgradeStateTest#seedState' "$RUNNER_TEMP/owner-upgrade-seed.txt" -e upgradeToken "$token"
  adb shell am force-stop "$MOBILE_ID"
  adb install -r "$MOBILE_APK"
  instrument 'com.anxiong.nicevideos.UpgradeStateTest#verifyStateAfterUpgrade' "$RUNNER_TEMP/owner-upgrade-test.txt" \
    -e upgradeToken "$token" -e expectedVersionName "$VERSION_NAME" -e expectedVersionCode "$VERSION_CODE"
fi

adb shell pm path "$MOBILE_ID"
out="$RUNNER_TEMP/nice-mobile-api35-result.txt"
instrument 'com.anxiong.nicevideos.ServerDownloadTest,com.anxiong.nicevideos.DirectDownloadTest,com.anxiong.nicevideos.ServerUploadTest,com.anxiong.nicevideos.BatchDeleteDownloadsTest' "$out"
for suite in ServerDownloadTest DirectDownloadTest ServerUploadTest BatchDeleteDownloadsTest; do
  grep -Fq "class=com.anxiong.nicevideos.$suite" "$out"
done
