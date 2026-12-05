#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [ "$(uname -s)" != Darwin ]; then
  echo '需要在安装 Xcode 的 Mac 上运行。' >&2
  exit 1
fi
for setup_tool in xcodegen python3; do
  command -v "$setup_tool" >/dev/null || {
    echo '请先安装 XcodeGen，并确认 Python 3 可用：brew install xcodegen python' >&2
    exit 1
  }
done
xcodebuild -version >/dev/null
bash prepare-icons.sh
ios15_spec="$(python3 -c 'import tempfile; f = tempfile.NamedTemporaryFile(dir=".", prefix=".project-setup-", suffix=".json", delete=False); print(f.name); f.close()')"
trap 'rm -f -- "$ios15_spec"' EXIT
python3 ../tools/ios15_project.py prepare --output "$ios15_spec"
xcodegen generate --spec "$ios15_spec"
printf '%s\n' 'iOS 15 工程与 App 图标已准备：ios15/NiceVideos15.xcodeproj。'
