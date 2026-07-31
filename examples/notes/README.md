# Notes example

A small but complete notes app built entirely on Sleipnir's **public APIs** — the
framework's own end-to-end proof (brief Milestone 10). It exercises every MVP-2
feature an application developer touches:

- **typed commands** with **structured errors** (`notes:list/get/create/update/delete/search/export/copy`);
- an Odin→JS **event** (`notes:changed`) that refreshes the list after any mutation;
- the native **dialogs** capability (Export → save dialog) and **clipboard** capability (Copy);
- the standalone **frontend SDK** (`@sleipnir/runtime`) with a framework-agnostic hash router;
- a **standalone embedded binary** with no Node.js at runtime.

## Layout

```
examples/notes/
  main.odin        the only framework adapter: typed handlers → the store, emit, dialogs, clipboard
  store/           package store: pure domain + SQLite; imports no runtime/protocol/capability code
  frontend/        its own Vite app; consumes @sleipnir/runtime via a source alias
  sleipnir.json    the app manifest (product name, identifier, dev/build config)
```

Persistence is **SQLite**, an *example-only* dependency (the runtime core stays
SQLite-free). The database lives at `$XDG_DATA_HOME/sleipnir-notes/notes.db`
(default `~/.local/share/sleipnir-notes/notes.db`).

## Build & run (Linux / WebKitGTK)

One-time, install the example frontend's dev toolchain:

```sh
npm --prefix examples/notes/frontend install
```

**Production (single embedded binary, no Node.js):**

```sh
make notes          # builds the frontend, packs the archive, compiles ./sleipnir-notes
./sleipnir-notes
```

**Development (two terminals, Vite HMR):**

```sh
make notes-dev-frontend   # terminal 1: the Vite dev server
make notes-dev            # terminal 2: the app pointed at the dev server
```

## Why the Makefile and not `sleipnir build`?

The `sleipnir` CLI builds the hello example, but two of its current assumptions do
not yet fit a capability app that lives in its own directory:

1. it writes the embedded `generated/` archive package **beside the config file**,
   whereas the runtime imports a fixed `../generated` (so the archive must land in
   the repo-root `generated/`, which the Makefile targets do); and
2. its link flags are **WebKit-only**, while this app also links GTK (dialogs,
   clipboard) and `sqlite3`.

Both are honest CLI gaps surfaced by the first real capability + native-dependency
example; teaching the CLI per-app link libraries and a configurable archive
location is follow-up work, tracked on the MVP-2 map. Until then this example builds
through the dedicated `make notes` / `make notes-dev` targets, exactly the way the
hello example's production binary is built by `make build` (also a direct
`odin build`, not the CLI).
