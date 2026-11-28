#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d /tmp/psvr2-tests.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

LIBUSB_CFLAGS="$(pkg-config --cflags libusb-1.0 2>/dev/null || echo "-I$(brew --prefix libusb)/include/libusb-1.0")"
LIBUSB_LDFLAGS="$(pkg-config --libs libusb-1.0 2>/dev/null || echo "-L$(brew --prefix libusb)/lib -lusb-1.0")"
ARCH="$(uname -m)"

echo "==> Building & running C core tests"
clang -O2 -Wall -Wextra -std=c11 -mmacosx-version-min=13.0 \
	${=LIBUSB_CFLAGS} \
	"$ROOT_DIR/tests/c_core_tests.c" \
	"$ROOT_DIR/player/cpsvr2.c" \
	"$ROOT_DIR/player/lut.c" \
	${=LIBUSB_LDFLAGS} \
	-o "$TMP_DIR/c_core_tests"
"$TMP_DIR/c_core_tests"

echo "==> Building & running Swift unit tests"
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/psvr2-cmc}" \
swiftc -O -target "${ARCH}-apple-macosx13.0" \
	"$ROOT_DIR/tests/PlayerTests.swift" \
	"$ROOT_DIR/player/MediaFormat.swift" \
	"$ROOT_DIR/player/meta.swift" \
	-framework Foundation -framework AVFoundation -framework CoreGraphics -framework Metal \
	-o "$TMP_DIR/player_tests"
"$TMP_DIR/player_tests"
