# Sleipnir build workflow. The underlying commands are intentionally plain so
# they stay understandable without reading the Makefile (see AGENTS.md).

.PHONY: dev-frontend dev-app build-frontend generate libwebview build check clean

# --- Development (two terminals) ---

dev-frontend:            ## Terminal 1: start the Vite dev server
	npm --prefix frontend run dev

dev-app:                 ## Terminal 2: run the example against the dev server
	odin run examples/hello

# --- Native library ---

libwebview:              ## Build the vendored webview/webview into a static lib
	platform/webview/native/build_libwebview.sh

# --- Production ---

build-frontend:          ## Build the Vite frontend into frontend/dist
	npm --prefix frontend run build

generate: build-frontend ## Embed frontend/dist into generated Odin source
	odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin

build: generate libwebview ## Produce the standalone executable
	odin build examples/hello -out:sleipnir-hello

# --- Checks ---

check:                   ## Type-check every Odin package
	odin check runtime -no-entry-point
	odin check platform/webview -no-entry-point
	odin check generated -no-entry-point
	odin check tools/asset_generator
	odin check examples/hello

clean:
	rm -rf frontend/dist frontend/node_modules sleipnir-hello
