#!/usr/bin/env sh
# Build platform/webview/native/libwebview.a from the vendored webview/webview
# headers. Static archive that platform/webview/bindings.odin foreign-imports.
#
# Recipe validated in the ticket-01 spike (see docs/research/webview-library.md):
# webview/webview is header-only C++, so one TU (lib.cc = #include
# <webview/webview.h>) compiled with -DWEBVIEW_STATIC exposes the C API with
# external linkage; ar archives it. Linking against WebKitGTK + libstdc++ is the
# runtime build's job (odin build -extra-linker-flags), not this step's.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PKG=webkit2gtk-4.1

if ! command -v pkg-config >/dev/null 2>&1; then
	echo "error: pkg-config not found. Install pkg-config and the WebKitGTK dev packages." >&2
	exit 1
fi

if ! pkg-config --exists "$PKG"; then
	echo "error: '$PKG' development package not found (pkg-config --exists $PKG failed)." >&2
	echo "       On Debian/Ubuntu: sudo apt install libwebkit2gtk-4.1-dev" >&2
	echo "       On Fedora:        sudo dnf install webkit2gtk4.1-devel" >&2
	exit 1
fi

CXX=${CXX:-g++}
OUT="$HERE/libwebview.a"
OBJ="$HERE/webview.o"

echo "building libwebview.a against $PKG $(pkg-config --modversion "$PKG")"

# shellcheck disable=SC2046 # pkg-config emits a space-separated flag list
"$CXX" -c -std=c++17 -DWEBVIEW_STATIC -fPIC \
	-I"$HERE/webview/include" \
	$(pkg-config --cflags "$PKG") \
	"$HERE/lib.cc" -o "$OBJ"

ar rcs "$OUT" "$OBJ"
rm -f "$OBJ"

echo "wrote $OUT"
