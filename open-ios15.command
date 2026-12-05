#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/ios15"
bash setup.sh
exec open NiceVideos15.xcodeproj
