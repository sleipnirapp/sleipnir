#!/usr/bin/env sh
# Build platform/webview/native/libwebview.a from the vendored webview/webview
# headers. Static archive that platform/webview/bindings.odin foreign-imports.
#
# Recipe validated in the ticket-01 spike (see docs/research/webview-library.md):
# webview/webview is header-only C++, so one TU (lib.cc = #include
# <webview/webview.h>) compiled with -DWEBVIEW_STATIC exposes the C API with
# external linkage; ar archives it. The webview.h include auto-selects the
# platform backend from the compiler's OS macros (WebKitGTK on Linux, Cocoa +
# WKWebView on macOS). Linking the platform libraries/frameworks the backend
# needs (WebKitGTK + libstdc++ on Linux, WebKit + Cocoa on macOS) is the runtime
# build's job (odin build -extra-linker-flags / the Makefile / the CLI), not this
# step's.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT="$HERE/libwebview.a"
OBJ="$HERE/webview.o"

case "$(uname -s)" in
Darwin)
	# macOS: the Cocoa/WKWebView backend (detail/backends/cocoa_webkit.hh) is
	# Objective-C++, so lib.cc is compiled as ObjC++ (-x objective-c++). No
	# pkg-config — the backend links against system frameworks (WebKit, Cocoa),
	# which the runtime build passes as -framework flags. -Wno-auto-var-id
	# silences a benign upstream `auto`-deduced-`id` warning in the vendored
	# backend. The darwin platform sub-headers (detail/platform/darwin/**) were
	# restored from the pinned upstream commit (see webview/COMMIT).
	CXX=${CXX:-clang++}
	echo "building libwebview.a for macOS (Cocoa/WKWebView backend)"
	"$CXX" -c -std=c++17 -DWEBVIEW_STATIC -fPIC \
		-x objective-c++ \
		-Wno-auto-var-id \
		-I"$HERE/webview/include" \
		"$HERE/lib.cc" -o "$OBJ"
	;;
*)
	# Linux (and other pkg-config hosts): the WebKitGTK backend. pkg-config
	# resolves the distro-specific WebKitGTK cflags.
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
	echo "building libwebview.a against $PKG $(pkg-config --modversion "$PKG")"
	# shellcheck disable=SC2046 # pkg-config emits a space-separated flag list
	"$CXX" -c -std=c++17 -DWEBVIEW_STATIC -fPIC \
		-I"$HERE/webview/include" \
		$(pkg-config --cflags "$PKG") \
		"$HERE/lib.cc" -o "$OBJ"
	;;
esac

ar rcs "$OUT" "$OBJ"
rm -f "$OBJ"

echo "wrote $OUT"
