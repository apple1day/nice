#!/usr/bin/env bash
# Fixed-device entry point for NiceVideos 15.
set -euo pipefail
signing_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
signing_team=

usage() {
  cat <<'USAGE'
用法：bash refresh-ios15-signing.sh [--team TeamID]

强制续签并覆盖安装 NiceVideos 15 到固定手机：
  123 · 15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8

默认保留本地工程的 Team 和 Bundle ID。首次配置可用 --team 指定 Team。
iOS 15/16 真机需要 ios-deploy；请先退出 Xcode，并连接、解锁及信任手机。
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --team)
      if [ "$#" -lt 2 ]; then
        echo '--team 后需要 Team ID。' >&2
        exit 2
      fi
      case "$2" in
        ''|*[!A-Za-z0-9]*) echo 'Team ID 只能包含英文字母和数字。' >&2; exit 2 ;;
      esac
      signing_team=$2
      shift 2
      ;;
    *) echo "不支持的参数：$1。查看用法：bash refresh-ios15-signing.sh --help" >&2; exit 2 ;;
  esac
done

if [ -n "$signing_team" ]; then
  exec sh "$signing_root/refresh.sh" --force-renew --variant ios15 \
    --device-ios15 15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8 --team-ios15 "$signing_team"
fi
exec sh "$signing_root/refresh.sh" --force-renew --variant ios15 \
  --device-ios15 15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8
