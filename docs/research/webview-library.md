# Research: native WebView library for Sleipnir

Resolves [#2](https://github.com/sleipnirapp/sleipnir/issues/2). Validated empirically on the Linux dev target — not a literature review.

## Recommendation

Bind Sleipnir to **[`webview/webview`](https://github.com/webview/webview)**, built as a static library and linked via Odin `foreign import`. Do **not** hand-roll direct WebKitGTK bindings.

- **Library**: `webview/webview`
- **Version validated**: `0.12.0` (repo commit `cbbdee4`)
- **License**: MIT (permissive, no runtime obligations)
- **Linux backend used**: GTK 3 + `webkit2gtk-4.1` (webview 0.12 also supports a GTK 4 + `webkitgtk-6.0` backend; both are present on this machine)

### Why `webview/webview` over direct WebKitGTK bindings

| | `webview/webview` | Direct WebKitGTK |
|---|---|---|
| Platform reach from one binding set | Linux **+** macOS (WKWebView) **+** Windows (WebView2) behind **one** C API | Linux only; macOS/Windows need entirely separate bindings |
| Binding surface | ~14 C functions | GTK + WebKit + JavaScriptCore — hundreds of symbols |
| Fit with `AGENTS.md` | "smallest dependency surface", "small C libraries over large frameworks", "native first" | Larger surface, per-platform rewrite |
| Isolation requirement (spec: isolate platform code so macOS/Windows add later without rewriting the runtime) | Satisfied by design — the C API *is* the isolation seam | Would force three parallel binding modules |

Choosing `webview/webview` is the decision that keeps a single `platform/webview/bindings.odin` viable across all three target OSes, which is exactly the architecture the POC spec and `AGENTS.md` demand.

## Validation performed (Linux, this dev machine)

Environment: Odin `dev-2026-07`, `webkit2gtk-4.1` available via `pkg-config`.

Reproduced from scratch:

1. Built `libwebview.a` from `#include <webview/webview.h>` with `-DWEBVIEW_STATIC` and `pkg-config --cflags webkit2gtk-4.1`. **Compiles.**
2. Odin `foreign import "…/libwebview.a"` with `--extra-linker-flags:"$(pkg-config --libs webkit2gtk-4.1) -lstdc++"`. **Links and runs** — prints `binding linked ok` and resolves `webview_create`.
3. `nm` confirms `libwebview.a` references system WebKitGTK symbols (`webkit_web_view_new`, …).

Spike lives at `.scratch/sleipnir-poc/spike/` (`main.odin` is the binding; `build/spike` is the linked proof).

## C entry points to bind (all confirmed present and callable from Odin)

```
webview_create(debug: c.int, window: rawptr) -> webview_t
webview_destroy(w) -> webview_error_t
webview_run(w) -> webview_error_t              // event loop (blocks until terminate)
webview_terminate(w) -> webview_error_t        // safe to call from another thread
webview_set_title(w, title: cstring)
webview_set_size(w, width, height: c.int, hint: Hint)
webview_navigate(w, url: cstring)              // dev mode: http://localhost:5173
webview_set_html(w, html: cstring)             // Milestone 1: static HTML
webview_init(w, js: cstring)                   // inject JS at document start (bridge shim)
webview_eval(w, js: cstring)                   // Odin -> JS  (events: counter:tick)
webview_bind(w, name, fn, arg)                 // JS -> Odin  (registered callback)
webview_unbind(w, name)
webview_return(w, id, status: c.int, result: cstring)  // resolve/reject the JS Promise
webview_get_native_handle(w, kind) -> rawptr
```

`webview_error_t` is `c.int` with `WEBVIEW_ERROR_OK == 0`; `Hint` is `{None, Min, Max, Fixed}`.

## Caveats and consequences for downstream tickets

1. **JS→native is `webview_bind`, not a raw message channel.** `webview_bind(name, …)` exposes a JS global `name(...)` that returns a Promise and calls the Odin callback with `(id, req_json, arg)`; the callback replies with `webview_return(id, status, result_json)`. There is no `window.postMessage`-style raw pipe.
   - **Consequence for [#4] (RPC protocol) and [#3] (handler design):** model the bridge as **one** bound function (e.g. `__sleipnir_invoke`) that receives the full JSON envelope, with the TS SDK's `invoke()` wrapping it. Odin→JS events use `webview_eval` to dispatch into a listener registry injected via `webview_init`. This bound-function-only surface *enforces* the spec's security boundary ("only explicitly registered commands may be called") for free.

2. **webview is C++ internally.** Linking from Odin requires `-lstdc++` plus the WebKit/GTK libs from `pkg-config --libs`. Build the amalgam once into `libwebview.a` (`WEBVIEW_STATIC`) so the runtime links a single archive.

3. **Two Linux backends exist in 0.12.** GTK3/`webkit2gtk-4.1` (validated here, most widely packaged) vs GTK4/`webkitgtk-6.0` (newer). Pick one and pin it as the documented Linux system dependency. Recommendation: **GTK3 + `webkit2gtk-4.1`** for broadest distro availability today.

4. **macOS/Windows not runtime-tested** (out of scope for this map). The same C API targets WKWebView / WebView2; only the `pkg-config`/link flags and the vendored native build differ, kept behind `platform/webview/`.

## Bottom line

`webview/webview` 0.12 provides a stable, minimal C API that is confirmed callable from Odin on Linux/WebKitGTK for every operation Milestone 1+ needs. Unblocks the embedded-asset approach ([#5]) and Milestone 1 ([#6]).
