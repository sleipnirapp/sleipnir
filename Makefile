# Sleipnir build workflow. The underlying commands are intentionally plain so
# they stay understandable without reading the Makefile (see AGENTS.md).

# Link flags for the Odin build. Odin foreign-imports libwebview.a; these satisfy
# its references to the platform WebView backend. The set is OS-specific — WebKitGTK
# via pkg-config on Linux, the WebKit/Cocoa frameworks on macOS — so it is selected
# from `uname` here rather than hardcoded (see the ticket-01/macOS-port research).
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
# macOS: the Cocoa/WKWebView backend links the WebKit + Cocoa frameworks and libc++
# (the analog of Linux's -lstdc++, since libwebview.a is C++). No pkg-config: system
# frameworks are named directly. The tray backend is part of the runtime but needs no
# separate library on macOS (NSStatusItem is in AppKit, under the Cocoa umbrella).
# Carbon supplies RegisterEventHotKey for the global-shortcuts backend (ticket 13);
# UserNotifications supplies UNUserNotificationCenter for the notifications backend (ticket 14).
MAC_FRAMEWORKS := -framework WebKit -framework Cocoa -framework Carbon -framework UserNotifications -lc++
ODIN_LDFLAGS := -extra-linker-flags:"$(MAC_FRAMEWORKS)"
# The dialogs/clipboard capabilities use AppKit (NSAlert/NSOpenPanel/NSPasteboard),
# which the Cocoa framework already provides — so they need no library beyond the base
# set, unlike Linux where gtk-3.0 is added.
GTK_LDFLAGS  := -extra-linker-flags:"$(MAC_FRAMEWORKS)"
# The Notes example adds SQLite (-lsqlite3, resolved from the system/Homebrew dylib) on
# top of the base frameworks; kept separate so only the app that needs SQLite links it.
NOTES_LDFLAGS := -extra-linker-flags:"$(MAC_FRAMEWORKS) -lsqlite3"
else
# Linux (and other pkg-config hosts): the WebKitGTK backend, resolved via pkg-config so
# the long, distro-specific library list never gets hardcoded.
WEBKIT_PKG  := webkit2gtk-4.1

# The system tray (0.4.0 ticket 11) is part of the runtime, so EVERY Sleipnir binary
# links the StatusNotifierItem backend (libayatana-appindicator3, spike-09 choice).
# Unlike gtk-3, it is NOT a transitive dependency of WebKit, so it must be named on
# every link line that pulls in the runtime. pkg-config resolves the distro-specific
# library list (it transitively pulls in gtk-3/gdk-3/glib/gio too). A clean target
# needs libayatana-appindicator3-dev (Debian/Ubuntu).
TRAY_PKG    := ayatana-appindicator3-0.1

ODIN_LDFLAGS := -extra-linker-flags:"$(shell pkg-config --libs $(WEBKIT_PKG) $(TRAY_PKG)) -lstdc++"

# The GTK capabilities (dialogs, clipboard) link the gtk-3.0 libraries alongside
# the WebView, so their tests need gtk-3.0 in addition to WebKit. One combined
# pkg-config line keeps the distro-specific list out of the source, matching
# ODIN_LDFLAGS. gtk+-3.0 also pulls in gdk-3 (the clipboard's gdk_atom_intern).
GTK_PKG      := gtk+-3.0
GTK_LDFLAGS  := -extra-linker-flags:"$(shell pkg-config --libs $(WEBKIT_PKG) $(GTK_PKG) $(TRAY_PKG)) -lstdc++"

# The Notes example (Milestone 10) links both GTK capabilities (dialogs, clipboard)
# and SQLite on top of the WebView, so its build adds gtk+-3.0 and sqlite3 to the
# WebKit pkg-config line. Kept separate from the hello flags so only the app that
# needs SQLite links it (AGENTS.md: smallest surface per binary).
NOTES_LDFLAGS := -extra-linker-flags:"$(shell pkg-config --libs $(WEBKIT_PKG) $(GTK_PKG) $(TRAY_PKG) sqlite3) -lstdc++"
endif

# The runtime imports its embedded assets + capability grants through the `gen`
# named collection (X3): `import "gen:generated"` resolves to <collection>/generated.
# Repo-level builds/tests use the repo root (its generated/ holds the shared asset
# archive + a deny-all default grants file); the Notes example uses its own directory
# so its per-app generated/ never clobbers the repo one. Passed on every odin
# invocation that compiles the runtime (directly or transitively).
GEN       := -collection:gen=$(CURDIR)
NOTES_GEN := -collection:gen=$(CURDIR)/examples/notes

.PHONY: dev-frontend dev-app build-frontend generate libwebview build cli check test test-frontend \
	runtime-slice runtime-slice-check notes notes-frontend notes-dev notes-dev-frontend clean

# --- Development (two terminals) ---

dev-frontend:            ## Terminal 1: start the Vite dev server
	npm --prefix frontend run dev

dev-app: libwebview      ## Terminal 2: run the example against the Vite dev server
	odin run examples/hello -define:SLEIPNIR_ASSET_MODE=dev $(GEN) $(ODIN_LDFLAGS)

# --- Native library ---

libwebview:              ## Build the vendored webview/webview into a static lib
	platform/webview/native/build_libwebview.sh

# --- Production ---

build-frontend:          ## Build the Vite frontend into frontend/dist
	npm --prefix frontend run build

generate: build-frontend ## Pack frontend/dist into the embedded .slpassets archive
	odin run tools/asset_generator -- frontend/dist generated

build: generate libwebview ## Produce the standalone executable (embedded assets)
	odin build examples/hello -define:SLEIPNIR_ASSET_MODE=embedded -out:sleipnir-hello $(GEN) $(ODIN_LDFLAGS)

# --- Notes example (Milestone 10) ---
#
# A self-contained capability app (examples/notes) with its own frontend. It is
# built through these dedicated targets rather than the `sleipnir` CLI because it
# links GTK + SQLite (the CLI links WebKit only) and, like `build`, regenerates the
# shared embedded archive from its own dist before compiling (the runtime imports a
# fixed ../generated). See examples/notes/README.md.

notes-frontend:          ## Build the Notes example's Vite frontend into its dist
	npm --prefix examples/notes/frontend run build

notes: notes-frontend libwebview ## Build the standalone Notes example (embedded assets)
	odin run tools/asset_generator -- examples/notes/frontend/dist examples/notes/generated
	odin build examples/notes -define:SLEIPNIR_ASSET_MODE=embedded -out:sleipnir-notes $(NOTES_GEN) $(NOTES_LDFLAGS)

notes-dev-frontend:      ## Terminal 1: start the Notes example's Vite dev server
	npm --prefix examples/notes/frontend run dev

notes-dev: libwebview    ## Terminal 2: run the Notes example against its Vite dev server
	odin run examples/notes -define:SLEIPNIR_ASSET_MODE=dev $(NOTES_GEN) $(NOTES_LDFLAGS)

cli:                     ## Build the `sleipnir` CLI binary (config-driven build/dev)
	# The CLI imports only the config package and the standard library (no runtime
	# or platform), so it needs no WebKit link flags. It resolves those itself, via
	# pkg-config, only when it shells out to `odin build` for the target app.
	odin build cmd/sleipnir -out:sleipnir

# --- Universal SDK slice (maintainer) ---
#
# Regenerate the committed universal TypeScript slice (packages/runtime/src/generated) from the
# dedicated reference app in tools/contract_reference, which registers exactly the full built-in
# `sleipnir:*` capability set. Kept out of `build`/`generate` because it rewrites the SDK, not an
# app; run it (and commit the result) only when the runtime's built-in capability set changes.
# See docs/application-contract.md.

runtime-slice: cli libwebview ## Regenerate the committed universal SDK slice from the reference app
	./sleipnir generate --runtime frontend/packages/runtime/src/generated tools/contract_reference

runtime-slice-check: cli libwebview ## Drift guard: fail if the committed slice is stale (writes nothing)
	./sleipnir generate --runtime frontend/packages/runtime/src/generated --check tools/contract_reference

# --- Checks ---

check: libwebview        ## Type-check every Odin package
	odin check runtime -no-entry-point $(GEN)
	odin check platform/webview -no-entry-point
	odin check platform/dialogs -no-entry-point
	odin check dialogs -no-entry-point
	odin check platform/clipboard -no-entry-point
	odin check clipboard -no-entry-point
	odin check capabilities -no-entry-point $(GEN)
	odin check capabilities/filesystem -no-entry-point $(GEN)
	odin check capabilities/shell -no-entry-point $(GEN)
	odin check capabilities/paths -no-entry-point $(GEN)
	odin check contract -no-entry-point
	odin check archive -no-entry-point
	odin check config -no-entry-point
	odin check generated -no-entry-point
	odin check tools/asset_generator
	odin check examples/hello $(GEN)
	odin check examples/notes/store -no-entry-point
	odin check examples/notes $(GEN)
	odin check tools/contract_reference $(GEN)
	odin check cmd/sleipnir

test: libwebview generate ## Run the Odin tests
	# Runtime/protocol/event/asset units live in the sibling `tests` package, which
	# imports runtime and so needs the WebKit link flags. `_test.odin` is not a
	# special suffix in Odin, so the MIME unit lives in the generator's own
	# `package main` and runs without any native dependency.
	odin test tests $(GEN) $(ODIN_LDFLAGS)
	odin test tools/asset_generator
	# The archive packer has no native dependency, so it runs without link flags.
	odin test archive
	# The config loader is a plain CLI-side package (no runtime/native import), so
	# it also runs without link flags.
	odin test config
	# The `sleipnir` CLI is a plain package main (config + stdlib only), so its
	# build-helper unit tests run without link flags, like the asset generator.
	odin test cmd/sleipnir
	# The lifecycle memory tests reach package-private clone/free helpers, so they
	# live inside the runtime package itself and run headless (no window opened).
	odin test runtime $(GEN) $(ODIN_LDFLAGS)
	# The dialogs capability links GTK (platform/dialogs) and the WebView seam, so
	# it needs the combined flags. The test itself opens no dialog — it exercises
	# the pure filter translation headless — but linking it proves the GTK bindings
	# resolve against the real libraries.
	odin test dialogs $(GTK_LDFLAGS)
	# The clipboard capability links GTK/GDK (platform/clipboard) and the WebView
	# seam, so it shares the same combined flags. Its test opens no clipboard — it
	# checks the No_Window guard headless — but linking it proves the GTK/GDK
	# bindings resolve.
	odin test clipboard $(GTK_LDFLAGS)
	# The capabilities package wires dialogs/clipboard onto the runtime's gated path,
	# so it links the combined GTK + WebView flags. Its tests are headless (filter
	# translation + registration metadata); linking proves the GTK/GDK symbols resolve.
	odin test capabilities $(GEN) $(GTK_LDFLAGS)
	# The scoped filesystem capability is stdlib-only (no GTK, no WebView), so its
	# security units — traversal, symlink escape, selected-path grants, binary
	# round-trip — run headless with no link flags at all.
	odin test capabilities/filesystem $(GEN)
	# The safe external-URL capability (shell.openExternal) is stdlib-only too — the OS
	# opener is a plain subprocess, so its validation + gate + seam units run headless
	# with no link flags, exactly like the filesystem capability.
	odin test capabilities/shell $(GEN)
	# The application-directories capability (paths.getApplicationDirectories) is stdlib-only too —
	# it reads XDG/executable-path facts and hands out strings, so its resolution + gate + seam units
	# run headless with no link flags, exactly like the shell and filesystem capabilities.
	odin test capabilities/paths $(GEN)
	# The contract type-system + JSON/TS generator is stdlib + core:reflect only (it
	# walks base:runtime Type_Info, never importing the sleipnir runtime), so its
	# determinism + rejection units also run headless with no link flags.
	odin test contract
	# The Notes example's store is a pure domain + SQLite package (no runtime/GTK),
	# so its deterministic units run headless against an in-memory database, linking
	# only libsqlite3.
	odin test examples/notes/store -extra-linker-flags:"-lsqlite3"
	# The Notes adapter's wire-contract tests marshal/unmarshal the command payloads
	# to prove their JSON field names match the frontend. They are pure (no store, no
	# window) but the package links GTK + SQLite like the app it lives in.
	odin test examples/notes $(GEN) $(NOTES_LDFLAGS)

test-frontend:           ## Run the standalone frontend SDK unit tests (Node built-in runner)
	# The @sleipnir/api package (frontend/packages/api) is a workspace of the
	# frontend; its `test` script compiles the SDK and runs Node's --test against
	# the built ESM. Kept separate from `test` so the Odin suite never depends on a
	# Node install; run both when touching the SDK.
	npm --prefix frontend run test:sdk

clean:
	rm -rf frontend/dist frontend/node_modules sleipnir-hello
	rm -rf examples/notes/frontend/dist examples/notes/frontend/node_modules sleipnir-notes
