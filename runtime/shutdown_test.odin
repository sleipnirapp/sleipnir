package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The deterministic shutdown sequence (lifecycle.odin, prompt §30/§34 "Shutdown"). These are the
// headless half of the shutdown guarantees: an active task is cancelled and JOINED before anything
// is freed (application state outlives its tasks), the sequence is idempotent so every resource is
// released exactly once, a queued event during exit is dropped rather than delivered into a dying
// page, and a frontend command that races into .Stopping gets a structured RUNTIME_SHUTTING_DOWN.
//
// No native WebView is opened. The app is kept out of the Running state at all times (its worker
// emits are dropped by emit's Running-only guard, exactly as in tasks_test.odin), so the shutdown
// path never calls webview.eval on a nil view — everything runs deterministically.

@(private = "file")
Shutdown_Probe_Event :: struct {}

@(private = "file")
Shutdown_Count_Result :: struct {
	value: int `json:"value"`,
}

// A task that spins until cancellation is requested, then aborts cooperatively — the "active task
// during shutdown" worker. shutdown_tasks must cancel and join it.
@(private = "file")
shutdown_spin_task :: proc(ctx: ^Task_Context, req: struct {}) -> (Shutdown_Count_Result, Command_Error) {
	for !task_cancelled(ctx) {
		time.sleep(time.Millisecond)
	}
	return {}, task_cancelled_error()
}

// A trivial application command handler — used only to prove dispatch refuses it during shutdown.
@(private = "file")
shutdown_noop_command :: proc(ctx: ^Command_Context, req: struct {}) -> (Shutdown_Count_Result, Command_Error) {
	return Shutdown_Count_Result{value = 7}, {}
}

// Build a headless App with every registry the shutdown sequence touches. The allocator is the
// process heap, not the test's tracking allocator, because a worker thread allocates its result
// through app.allocator and must not race the single-threaded tracker (same reason as tasks_test).
@(private = "file")
new_shutdown_test_app :: proc() -> App {
	return App {
		commands = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		events = make(map[string]Event_Entry),
		tasks = make(map[string]Task_Entry),
		task_records = make(map[string]^Task_Record),
		windows = make(map[string]^Window),
		menus = make(map[string]^Installed_Menu),
		fs_auth = make(map[string]Fs_Auth_Entry),
		allocator = runtime.default_context().allocator,
	}
}

@(private = "file")
free_shutdown_test_app :: proc(app: ^App) {
	shutdown_tasks(app) // cancel + join any still-running worker (no-op if none)
	free_task_records(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.events)
	delete(app.tasks)
	delete(app.task_records)
	delete(app.windows) // window_close_all only clears; the map itself is still allocated
	delete(app.menus) // nil-safe if shutdown_sequence already deleted it (menu_registry_free)
	delete(app.fs_auth)
}

@(private = "file")
shutdown_start_task :: proc(app: ^App, name: string) -> (Task_Info, bool) {
	payload := strings.concatenate({`{"name":"`, name, `"}`}, context.temp_allocator)
	resp := dispatch(app, Request{id = "s", command = TASK_START, payload = payload})
	if !resp.ok {
		return {}, false
	}
	info := Task_Info{}
	json.unmarshal_string(resp.payload, &info, allocator = context.temp_allocator)
	return info, info.id != ""
}

// An active task at shutdown is cancelled and JOINED before the sequence returns, and the
// application state outlives it (the record is still readable, the worker handle is nil'd). This is
// prompt §34 "Shutdown: active task" + §30 "state outlives tasks".
@(test)
shutdown_sequence_joins_active_task :: proc(t: ^testing.T) {
	app := new_shutdown_test_app()
	defer free_shutdown_test_app(&app)

	register_task(&app, "test:spin", shutdown_spin_task) // Created (zero value) — registration allowed
	info, ok := shutdown_start_task(&app, "test:spin")
	testing.expect(t, ok)
	testing.expect(t, info.id != "")

	// Simulate a claimed shutdown WITHOUT ever entering Running: the worker's lifecycle emits are
	// dropped (emit delivers only while Running), so the join never touches a WebView.
	sync.atomic_store(&app.state, Application_Status.Stopping)
	sync.atomic_store(&app.exit_reason, Application_Exit_Reason.Explicit_Request)

	shutdown_sequence(&app) // step 2 cancels + joins the spinning worker

	record, found := app.task_records[info.id]
	testing.expect(t, found) // state outlives the task: the record is still there
	testing.expect_value(t, load_status(record), Task_Status.Cancelled)
	testing.expect(t, record.thread == nil) // joined and cleared
	testing.expect_value(t, app.state, Application_Status.Stopping) // the sequence does not transition
}

// The whole sequence is idempotent: running it twice releases every resource exactly once and never
// crashes (prompt §34 "resources destroyed exactly once"; repeated shutdown safe). After it runs the
// window/menu/tray registries reflect that everything is gone.
@(test)
shutdown_sequence_is_idempotent :: proc(t: ^testing.T) {
	app := new_shutdown_test_app()
	defer free_shutdown_test_app(&app)

	sync.atomic_store(&app.state, Application_Status.Stopping)

	shutdown_sequence(&app)
	shutdown_sequence(&app) // second run must be a safe no-op — nothing is freed twice

	testing.expect_value(t, len(app.windows), 0)
	testing.expect_value(t, len(app.menus), 0) // menu_registry_free emptied + niled it
	testing.expect(t, app.tray == nil)
}

// A queued event emitted during exit is dropped, not delivered: once the state has left Running,
// emit refuses without touching the WebView (prompt §34 "queued event during exit").
@(test)
emit_refused_after_stopping :: proc(t: ^testing.T) {
	app := new_shutdown_test_app()
	defer free_shutdown_test_app(&app)

	register_event(&app, "test:evt", Shutdown_Probe_Event) // Created — registration allowed
	sync.atomic_store(&app.state, Application_Status.Stopping)

	testing.expect(t, !emit(&app, "test:evt", Shutdown_Probe_Event{}))
}

// A frontend application command that races into .Stopping is refused with a structured
// RUNTIME_SHUTTING_DOWN rather than running against an app being torn down (prompt §34 "frontend
// command during stopping"). The same command dispatched before shutdown runs normally, proving the
// guard is scoped to the shutting-down state.
@(test)
app_command_refused_during_stopping :: proc(t: ^testing.T) {
	app := new_shutdown_test_app()
	defer free_shutdown_test_app(&app)

	command(&app, "test:cmd", shutdown_noop_command) // Created — registration allowed

	// Before shutdown: the command runs.
	ok_resp := dispatch(&app, Request{id = "1", command = "test:cmd"})
	testing.expect(t, ok_resp.ok)

	// During shutdown: the command is refused with a structured error.
	sync.atomic_store(&app.state, Application_Status.Stopping)
	stop_resp := dispatch(&app, Request{id = "2", command = "test:cmd"})
	testing.expect(t, !stop_resp.ok)
	err, is_err := stop_resp.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "RUNTIME_SHUTTING_DOWN")
}
