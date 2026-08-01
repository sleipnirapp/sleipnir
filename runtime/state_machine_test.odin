package sleipnir

import "core:testing"

// The application lifecycle state machine (lifecycle.odin, ticket 03). These are the pure,
// headless half of prompt §34 "Application lifecycle": the legal transition table, clear
// failure on an invalid transition, the first-reason-wins shutdown claim, and the fact that
// no new work is admitted once shutdown has begun. No native WebView — App values are built
// directly and the tested procs never touch app.view (request_exit's terminate is guarded on
// a non-nil view), so everything runs deterministically.

// Each state and its single legal forward step; every other target must be rejected. This is
// the whole machine (Created->Starting->Running->Stopping->Stopped->Destroyed) plus the two
// teardown edges (Created->Destroyed for an app that never ran).
@(test)
valid_transition_table :: proc(t: ^testing.T) {
	all := []Application_Status{.Created, .Starting, .Running, .Stopping, .Stopped, .Destroyed}

	allowed :: proc(from, to: Application_Status) -> bool {
		#partial switch from {
		case .Created:  return to == .Starting || to == .Destroyed
		case .Starting: return to == .Running
		case .Running:  return to == .Stopping
		case .Stopping: return to == .Stopped
		case .Stopped:  return to == .Destroyed
		}
		return false
	}

	for from in all {
		for to in all {
			testing.expectf(
				t,
				is_valid_transition(from, to) == allowed(from, to),
				"is_valid_transition(%v, %v) should be %v",
				from,
				to,
				allowed(from, to),
			)
		}
	}
}

// transition advances the machine on a legal edge and reports .None.
@(test)
transition_advances_on_legal_edge :: proc(t: ^testing.T) {
	app := App{state = .Created}
	testing.expect_value(t, transition(&app, .Starting), Error.None)
	testing.expect_value(t, app.state, Application_Status.Starting)
	testing.expect_value(t, transition(&app, .Running), Error.None)
	testing.expect_value(t, app.state, Application_Status.Running)
}

// An out-of-order transition fails clearly (.Invalid_State) and leaves the state untouched —
// e.g. Running cannot jump straight to Destroyed; it must pass through Stopping/Stopped.
@(test)
transition_rejects_illegal_edge :: proc(t: ^testing.T) {
	app := App{state = .Running}
	testing.expect_value(t, transition(&app, .Destroyed), Error.Invalid_State)
	testing.expect_value(t, app.state, Application_Status.Running)

	fresh := App{state = .Created}
	testing.expect_value(t, transition(&fresh, .Running), Error.Invalid_State)
	testing.expect_value(t, fresh.state, Application_Status.Created)
}

// begin_shutdown claims the shutdown exactly once (Running->Stopping) and records the reason.
@(test)
begin_shutdown_claims_and_records_reason :: proc(t: ^testing.T) {
	app := App{state = .Running}
	testing.expect(t, begin_shutdown(&app, .Tray_Action))
	testing.expect_value(t, app.state, Application_Status.Stopping)
	testing.expect_value(t, app.exit_reason, Application_Exit_Reason.Tray_Action)
}

// First accepted shutdown request wins: a second begin_shutdown returns false and does NOT
// overwrite the original reason (prompt §20 "task and window cleanup does not overwrite the
// original reason"; repeated shutdown is safe).
@(test)
first_shutdown_reason_wins :: proc(t: ^testing.T) {
	app := App{state = .Running}
	testing.expect(t, begin_shutdown(&app, .Explicit_Request))
	testing.expect(t, !begin_shutdown(&app, .Last_Window_Closed))
	testing.expect_value(t, app.exit_reason, Application_Exit_Reason.Explicit_Request)
	testing.expect_value(t, app.state, Application_Status.Stopping)
}

// begin_shutdown only fires from Running: before the loop (Created/Starting) or after it has
// already been claimed (Stopping/Stopped/Destroyed) it returns false and changes nothing.
@(test)
begin_shutdown_only_from_running :: proc(t: ^testing.T) {
	for s in ([]Application_Status{.Created, .Starting, .Stopping, .Stopped, .Destroyed}) {
		app := App{state = s}
		testing.expectf(t, !begin_shutdown(&app, .Explicit_Request), "begin_shutdown should refuse from %v", s)
		testing.expect_value(t, app.state, s)
	}
}

// request_exit is the explicit exit primitive. On a Running app (nil view — the terminate is
// guarded) it initiates shutdown and returns .None; a repeat returns .Invalid_State without
// disturbing the recorded reason. Non-running apps also get .Invalid_State.
@(test)
request_exit_initiates_once :: proc(t: ^testing.T) {
	app := App{state = .Running}
	testing.expect_value(t, request_exit(&app, .Menu_Action), Error.None)
	testing.expect_value(t, app.state, Application_Status.Stopping)
	testing.expect_value(t, app.exit_reason, Application_Exit_Reason.Menu_Action)
	// Repeated request: already stopping, structured refusal, reason preserved.
	testing.expect_value(t, request_exit(&app, .Explicit_Request), Error.Invalid_State)
	testing.expect_value(t, app.exit_reason, Application_Exit_Reason.Menu_Action)

	fresh := App{state = .Created}
	testing.expect_value(t, request_exit(&fresh, .Explicit_Request), Error.Invalid_State)
	testing.expect_value(t, fresh.state, Application_Status.Created)
}

// Runtime_Failure is the one reason that implies a non-zero process exit code; every
// requested/expected shutdown is a clean 0 (lifecycle.odin exit_code_for).
@(test)
runtime_failure_implies_nonzero_exit_code :: proc(t: ^testing.T) {
	fail := App{state = .Running}
	begin_shutdown(&fail, .Runtime_Failure)
	testing.expect_value(t, fail.exit_code, 1)

	clean := App{state = .Running}
	begin_shutdown(&clean, .Explicit_Request)
	testing.expect_value(t, clean.exit_code, 0)
}

// The exit reason's wire spelling is the kebab-case string the frontend union expects
// (prompt §20), deliberately distinct from the Odin member names.
@(test)
exit_reason_wire_strings :: proc(t: ^testing.T) {
	testing.expect_value(t, exit_reason_string(.Explicit_Request), "explicit-request")
	testing.expect_value(t, exit_reason_string(.Last_Window_Closed), "last-window-closed")
	testing.expect_value(t, exit_reason_string(.Runtime_Failure), "runtime-failure")
}
