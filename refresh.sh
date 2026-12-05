#!/bin/sh
# POSIX entry point: both `sh refresh.sh` and `bash refresh.sh` are supported.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
command -v python3 >/dev/null 2>&1 || {
  echo '请先安装 Python 3（Xcode 命令行工具自带，或 brew install python）。' >&2
  exit 1
}
exec python3 "$root/tools/refresh_signing.py" "$@"
