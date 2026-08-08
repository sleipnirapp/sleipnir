package main

// The internal contract reference application (0.4.0 ticket 12, docs/application-contract.md).
//
// Maintainer-only. It registers exactly the full built-in `sleipnir:*` capability set and nothing
// app-specific: window / menu / tray / application come from create()'s register_builtins, and the
// opt-in native groups — dialog + clipboard (capabilities.register), the scoped filesystem
// (fs.register), safe external URLs (shell.register) and application directories (paths.register) —
// are added here.
// `sleipnir generate --runtime <dir> tools/contract_reference`
// compiles it in SLEIPNIR_MODE=generate (so run() dumps the contract instead of opening a window)
// and rewrites the committed universal SDK slice from it.
//
// It lives under tools/ rather than examples/ on purpose: the runtime's own generated slice must not
// depend on an example (AGENTS.md architecture boundaries). It carries no commands, events or tasks,
// so the reserved-only runtime slice it produces is the complete built-in surface and nothing else.

import capabilities "../../capabilities"
import fs "../../capabilities/filesystem"
import paths "../../capabilities/paths"
import shell "../../capabilities/shell"
import sleipnir "../../runtime"

main :: proc() {
	app, err := sleipnir.create({title = "Sleipnir Contract Reference", identifier = "dev.sleipnir.reference", entry_path = "/index.html"})
	if err != .None {
		panic("contract reference: could not create the application")
	}
	// Registration is unconditional and deny-by-default, so every reserved command appears in the
	// generated contract regardless of grants.
	capabilities.register(app)
	fs.register(app)
	shell.register(app)
	paths.register(app)
	// Under SLEIPNIR_MODE=generate, run() diverts to dump the contract and returns without opening a
	// window; the reference binary is never run in any other mode.
	if run_err := sleipnir.run(app); run_err != .None {
		panic("contract reference: run() failed")
	}
	sleipnir.destroy(app)
}
