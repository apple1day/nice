#!/bin/sh
# Keep the legacy iOS entry point, using the same backup/renewal implementation.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec sh "$root/refresh.sh" --variant ios "$@"
