# Platform support, versioning & CLI build


## Platform states

Use exactly three states; never claim support that isn't runtime-tested.

```text
Linux:   tested
macOS:   planned
Windows: planned
```

Requirements (prompt §27): Linux native-capability implementations must run; Linux dialogs, clipboard,
and filesystem scopes must be **runtime-tested**; dev mode and embedded production mode must work;
the generated TS API must work in the Notes app; unsupported platforms must **not** silently succeed
(`CAPABILITY_UNAVAILABLE` — see [error-model.md](error-model.md)); no unverified claims. The platform
seam stays macOS/Windows-ready but unimplemented — a **spec statement**, not build work this release.
`platforms` availability appears per-capability in the contract and in `inspect` output (see
[application-contract.md](application-contract.md)).

## Versioning (X4)

### Single source + propagation

`RUNTIME_VERSION` (`runtime/handshake.odin:24`) stays the **single authoritative source**. No
generated/derived version machinery (the mirror surface is tiny and Odin/npm live in different
toolchains). Bump `"0.1.0"` → **`"0.3.0-alpha"`**; symbol-following consumers auto-track. **Hand-carry
the mirrors** (this is the release checklist in [CHANGELOG-0.3.0-alpha.md](CHANGELOG-0.3.0-alpha.md)):

- 2 golden-JSON test strings: `runtime/handshake_test.odin:32`, `tests/handshake_test.odin:34` (tests
  fail otherwise — the intended catch).
- SDK `package.json` version: `frontend/packages/{api→runtime}/package.json:3` (coordinate with the
  X2 rename) + its `package-lock.json` mirror.

**`PROTOCOL_VERSION` stays `1`** (`runtime/protocol.odin:23`) — no breaking wire change in scope
(base64 bytes fit the existing envelope, `operation` is an additive optional key). Prompt §26: don't
bump protocol merely because the framework version changes.

**Left untouched** (documented choices, not oversights): example-app `sleipnir.json` versions (hello +
Notes) are *application* versions, independent of the framework; `config/config_test.odin` `0.1.0` is
fixture data; `frontend/**/package.json` `0.0.0` scaffolds are private, never published.

### Roadmap gap — honest jump `0.1.0 → 0.3.0-alpha`

No fabricated `0.2.0-alpha` release. **Create `CHANGELOG.md`** (none exists) stating: the prior tree
was `0.1.0`; the developer-runtime milestone the ROADMAP labels `0.2.0-alpha` landed under `0.1.0` and
was never separately tagged; this release is `0.3.0-alpha`. **Correct the ROADMAP's two "completed"
lines** (~94–96, ~1069) to say that work shipped under `0.1.0`. A history `git tag` can corroborate.

CLI carries **no** version literal today — nothing to change; a `--version` surface is optional, not
required.

## CLI build-gap fix (X3)

Today the CLI can't build a capability app: link flags are **WebKit-only**, the `generated/` location
is fixed at `../generated`, and Notes builds via bespoke Makefile targets (it links GTK + sqlite3).
Two config-declared inputs fix it — no build-graph engine, no source scanning, no plugin system.

### (a) Native libs → config-declared `build.linkLibraries`

An optional array of **pkg-config module names** (e.g. `["gtk+-3.0", "sqlite3"]`). The CLI always
links the base `webkit2gtk-4.1 -lstdc++` and appends `pkg-config --libs <declared…>`. A faithful port
of the Makefile's `NOTES_LDFLAGS`; `link_flags()` (`cmd/sleipnir/build.odin:207`) stays a pure,
unit-testable pkg-config call; deny-by-default (an app links only what it declares). Module names only
for now — a raw-`-l` passthrough is deferred until an app needs a lib with no `.pc` file.

Lands in `Build_Config` + its strict allowed-key set (`config/config.odin:196-206`) — the **same
schema bump** as X1's `capabilities` block (see [capabilities.md](capabilities.md)).

### (b) `generated/` location → an Odin named collection

Change the runtime import `import "../generated"` (`runtime/window.odin:6`) to a **named collection**;
the CLI passes `-collection:generated=<project_dir>/generated` on every `odin build`/`odin run`,
writing each app's archive **beside its own config**. This removes the fixed-`../generated` coupling
and lets an app live in its own directory with **no repo-root clobbering** when apps coexist. It is
also the substrate the `generate`-mode build and the [config grants embed](capabilities.md) ride.

**Accepted cost (document it):** touches one runtime import line, and **every non-CLI build path must
also pass the flag** — the Makefile `build`/`notes`/`dev-app`/`test` targets and `odin check
generated`; a bare `odin build examples/hello` without the collection flag stops compiling.

### Consequence for Notes

Notes now **builds through the CLI** (retiring the bespoke `make notes` targets); the per-app
`generated/` is what lets it build from `examples/notes/`. Same link-flag + collection substrate
serves the headless `-define:SLEIPNIR_MODE=generate` build
([application-contract.md](application-contract.md)).
