#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
swiftc Tests/Fixtures/windows.swift -o "$stage/windows"
SCREENPAIR_FIXTURE="$stage/windows" swift test --filter DualDisplayTests
