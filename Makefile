# Sleipnir build workflow. The underlying commands are intentionally plain so
# they stay understandable without reading the Makefile (see AGENTS.md).

# WebKitGTK + libstdc++ link flags for the Odin build, resolved via pkg-config so
# the long, distro-specific library list never gets hardcoded (see the ticket-01
# research). Odin foreign-imports libwebview.a; these satisfy its references.
WEBKIT_PKG  := webkit2gtk-4.1
ODIN_LDFLAGS := -extra-linker-flags:"$(shell pkg-config --libs $(WEBKIT_PKG)) -lstdc++"

.PHONY: dev-frontend dev-app build-frontend generate libwebview build check clean

# --- Development (two terminals) ---

dev-frontend:            ## Terminal 1: start the Vite dev server
	npm --prefix frontend run dev

dev-app: libwebview      ## Terminal 2: run the example (Milestone 1: shows static HTML)
	odin run examples/hello $(ODIN_LDFLAGS)

# --- Native library ---

libwebview:              ## Build the vendored webview/webview into a static lib
	platform/webview/native/build_libwebview.sh

# --- Production ---

build-frontend:          ## Build the Vite frontend into frontend/dist
	npm --prefix frontend run build

generate: build-frontend ## Embed frontend/dist into generated Odin source
	odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin

build: generate libwebview ## Produce the standalone executable
	odin build examples/hello -out:sleipnir-hello $(ODIN_LDFLAGS)

# --- Checks ---

check: libwebview        ## Type-check every Odin package
	odin check runtime -no-entry-point
	odin check platform/webview -no-entry-point
	odin check generated -no-entry-point
	odin check tools/asset_generator
	odin check examples/hello

clean:
	rm -rf frontend/dist frontend/node_modules sleipnir-hello
