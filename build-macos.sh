#!/bin/sh
# Builds the native macOS version (build/macos/BatteryHub.app) with Apple Clang and system frameworks.
# Everything macOS-only lives in macos/ and src/macos/.
#   ./build-macos.sh          build build/macos/BatteryHub.app
#   ./build-macos.sh test     run all portable and macOS unit/integration tests
#   ./build-macos.sh verify   verify architecture, linkage, plist, codesign, CLI, and live app launch
#   ./build-macos.sh clean    remove macOS build artifacts
set -e
cd "$(dirname "$0")"
exec make -f macos/Makefile.macos "$@"
