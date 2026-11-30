#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/ios15"
xcodegen generate
exec open NiceVideos15.xcodeproj
