#!/bin/sh
# Builds bin/libml_upscaler.dylib. Needs Apple's command line tools (xcode-select --install).
set -e
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../bin/libml_upscaler.dylib"
clang -dynamiclib -O2 -Wall -fobjc-arc -fvisibility=hidden -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 -framework Foundation \
	-install_name @rpath/libml_upscaler.dylib -o "$out" "$here/metalfx_jitter.m"
strip -x "$out"
codesign --force --sign - "$out"
