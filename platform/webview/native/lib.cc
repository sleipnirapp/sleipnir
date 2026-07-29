// Single translation unit for the webview/webview C API.
//
// webview/webview is header-only C++: including <webview/webview.h> in one .cc
// and compiling with -DWEBVIEW_STATIC gives the C entry points external linkage
// so they can be archived into libwebview.a and foreign-imported from Odin.
// This mirrors upstream's own core/src/webview.cc. See build_libwebview.sh.
#include <webview/webview.h>
