package webview

// Platform WebView bindings (WebView2 / WKWebView / WebKitGTK).
//
// OPEN DECISION — not yet bound. SLEIPNIR_POC.md requires validating that the
// chosen WebView library still supports all three target platforms and exposes
// a stable C API before committing to it. Once chosen:
//
//   * add the `foreign import` and procedure bindings here;
//   * place any compiled native artifacts under platform/webview/native/.
//
// Kept free of a foreign import for now so the package type-checks without the
// native library present.

Handle :: distinct rawptr

// TODO: create / navigate / eval / set_message_callback / run / destroy.
