package main

import sleipnir "../../runtime"

// The canonical Sleipnir example. Mirrors the public API sketched in
// SLEIPNIR_POC.md. Runs against the runtime scaffold; command registration and
// the counter:tick event are wired in once the runtime is implemented.

main :: proc() {
	app, err := sleipnir.create({
		title      = "Sleipnir Hello",
		width      = 1000,
		height     = 700,
		dev_url    = "http://localhost:5173",
		entry_path = "/index.html",
	})
	if err != .None {
		panic("Could not create Sleipnir application")
	}

	// TODO: sleipnir.command(app, "greet", greet) once typed handlers land.
	// TODO: emit a periodic counter:tick event.

	sleipnir.run(app)
}
