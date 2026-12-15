#!/usr/bin/env bash
# Optional arguments: a synthetic movie with audio and a missing-stream fixture.
# The test uses its own pasteboard and never posts keys or opens capture devices.
set -euo pipefail
caller=$PWD
cd "$(dirname "$0")/.."
out=.build/video-tests
mkdir -p "$out/module-cache"
clang -fobjc-arc -fmodules -fmodules-cache-path="$out/module-cache" -c Sources/SonaObjC/SonaObjC.m \
  -I Sources/SonaObjC/include -o "$out/SonaObjC.o"
swiftc -swift-version 5 -module-cache-path "$out/module-cache" \
  -I Sources/SonaObjC/include "$out/SonaObjC.o" \
  Sources/Murmur/{FrameworkException,FocusedElement,TextInserter,HotKeyBinding,HotKeyRouter}.swift \
  Sources/Murmur/Video/{Guard,Logic,VideoGesture,Paste,MotionHints,WordTiming,Recorder}.swift \
  Tests/VideoPromptTests.swift -o "$out/tests"
tests="$PWD/$out/tests"
cd "$caller"
"$tests" "$@"
