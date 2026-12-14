#!/bin/zsh
# Fast whole-module typecheck without touching .build (safe to run concurrently).
cd "$(dirname "$0")/.."
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
xcrun swiftc -typecheck -parse-as-library -swift-version 5 -sdk $SDK -target arm64-apple-macos14.0 \
  $(find Sources/Hearth -name '*.swift') 2>&1 | grep -E "error|warning: var|^Sources.*error" | head -${1:-40}
echo "typecheck exit: ${pipestatus[1]}"
