#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
file_checks_tmp="$(mktemp -d "${TMPDIR:-/tmp}/nice-file-checks.XXXXXX")"
trap 'rm -rf -- "$file_checks_tmp"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -parse-as-library Sources/FileStorage.swift Tests/FileStorageChecks.swift -o "$file_checks_tmp/file-storage-checks"
"$file_checks_tmp/file-storage-checks"
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -parse-as-library Sources/FileStorage.swift Sources/FileLibraryStore.swift Tests/FileLibraryStoreChecks.swift -o "$file_checks_tmp/file-store-checks"
"$file_checks_tmp/file-store-checks"
