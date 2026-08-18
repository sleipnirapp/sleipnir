package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import webview "../platform/webview"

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

// --- the whole-order integration (ticket 19) ----------------------------------
//
// The tests above and the per-capability units (watch_test / shortcuts_test / notifications_test /
// dragdrop_test / deeplinks_test) each cover ONE hook in isolation. The two below are the ticket-19
// whole-order assertions: with EVERY long-lived-resource capability live AT ONCE (an active task, a
// filesystem watcher, a global shortcut, a shown notification and a dropped-path fs_auth grant), one
// pass of shutdown_sequence releases every one of them — the watcher stopped, the shortcut unbound,
// the notification mappings cleared, the dropped grant revoked, the worker joined — each exactly once
// (a second pass is a safe no-op that releases nothing again), and the original exit reason/code the
// shutdown was claimed with is preserved through the whole teardown (prompt §17/§24/§30).

// Counts backend releases so the whole-order test can assert each native resource is torn down exactly
// once across two shutdown passes (idempotency at the seam, not just the registry length).
@(private = "file")
Release_Probe :: struct {
	watch_stops:      int,
	shortcut_unbinds: int,
}

// Minimal notification-backend state: just the monotonic server-id source the fake show() mints from
// (notifications_test's richer Fake_Notify is file-private there, so this file keeps its own).
@(private = "file")
Notify_State :: struct {
	next_id: u32,
}

@(private = "file")
counting_watch_backend :: proc(p: ^Release_Probe) -> Watch_Backend {
	return Watch_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		start = proc(user_data: rawptr, id: string, path: string, recursive: bool, kinds: Watch_Event_Kinds) -> bool {return true},
		stop = proc(user_data: rawptr, id: string) {(^Release_Probe)(user_data).watch_stops += 1},
		user_data = p,
	}
}

@(private = "file")
counting_shortcut_backend :: proc(p: ^Release_Probe) -> Shortcut_Backend {
	return Shortcut_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		bind = proc(user_data: rawptr, id: string, accelerator: string) -> (string, bool) {return accelerator, true},
		unbind = proc(user_data: rawptr, id: string) {(^Release_Probe)(user_data).shortcut_unbinds += 1},
		user_data = p,
	}
}

// A headless App wired with every registry AND backend the whole shutdown order touches, so a single
// sequence run exercises all hooks together. The notification backend always establishes (no daemon is
// contacted; the fake mints server ids), so a show mints a real mapping the sequence must clear.
@(private = "file")
new_whole_order_test_app :: proc(probe: ^Release_Probe, notify: ^Notify_State) -> App {
	app := new_shutdown_test_app()
	app.watchers = make(map[string]^Watcher, app.allocator)
	app.watch_backend = counting_watch_backend(probe)
	app.shortcuts = make(map[string]^Shortcut, app.allocator)
	app.shortcut_backend = counting_shortcut_backend(probe)
	app.notification_by_server = make(map[u32]string, app.allocator)
	app.notification_tags = make(map[string]u32, app.allocator)
	app.notification_icons = make(map[string]string, app.allocator)
	app.notification_backend = whole_order_notify_backend(notify)
	return app
}

// A notification backend that always shows, minting a fresh server id — enough for the whole-order test
// to create a live mapping without a D-Bus daemon. Mirrors notifications_test's fake, kept file-local so
// this file has no cross-file test dependency.
@(private = "file")
whole_order_notify_backend :: proc(state: ^Notify_State) -> Notification_Backend {
	return Notification_Backend {
		available = proc(user_data: rawptr) -> bool {return true},
		show = proc(user_data: rawptr, payload: webview.Notification_Payload) -> (u32, bool) {
			s := (^Notify_State)(user_data)
			s.next_id += 1
			return s.next_id, true
		},
		close = proc(user_data: rawptr, server_id: u32) {},
		user_data = state,
	}
}

// True when a Maybe(Command_Error) carries an error (the per-capability test files each have their own
// file-private version; this file keeps its own so it depends on none of them).
@(private = "file")
has_cmd_err :: proc(err: Maybe(Command_Error)) -> bool {
	_, has := err.?
	return has
}

@(private = "file")
free_whole_order_test_app :: proc(app: ^App) {
	free_shutdown_test_app(app)
	delete(app.watchers)
	delete(app.shortcuts)
	delete(app.notification_by_server)
	delete(app.notification_tags)
	delete(app.notification_icons)
}

// The whole-order guarantee: every long-lived-resource capability, live at once, is released exactly
// once by one shutdown pass, and a second pass releases nothing again (prompt §34 "resources destroyed
// exactly once"). This is the combined counterpart to each capability's own registry-free unit.
@(test)
shutdown_sequence_releases_every_capability_resource_once :: proc(t: ^testing.T) {
	probe := Release_Probe{}
	notify := Notify_State{}
	app := new_whole_order_test_app(&probe, &notify)
	defer free_whole_order_test_app(&app)

	// Stand up every resource while the app still admits work (state is Created, the zero value).
	register_task(&app, "test:spin", shutdown_spin_task)
	info, task_ok := shutdown_start_task(&app, "test:spin")
	testing.expect(t, task_ok)

	fw, werr := watch_start(&app, "/tmp/whole-order", true, WATCH_ALL_KINDS)
	testing.expect(t, !has_cmd_err(werr))
	testing.expect_value(t, fw.id, "watch-0") // checked here: the record (and its id string) is freed at shutdown
	testing.expect_value(t, len(app.watchers), 1)

	_, serr := register_shortcut(&app, "toggle", "Ctrl+Shift+Space")
	testing.expect(t, !has_cmd_err(serr))
	testing.expect_value(t, len(app.shortcuts), 1)

	_, nerr := show_notification(&app, Notifications_Show_Request{title = "Build done"})
	testing.expect(t, !has_cmd_err(nerr))
	testing.expect_value(t, len(app.notification_by_server), 1)

	fs_auth_add(&app, "/tmp/dropped", .Read, .File) // a dropped-path grant (drag-drop, ticket 11)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 1)

	// Claim shutdown WITHOUT ever entering Running (worker emits are dropped), freezing a real reason.
	sync.atomic_store(&app.state, Application_Status.Stopping)
	sync.atomic_store(&app.exit_reason, Application_Exit_Reason.Menu_Action)
	sync.atomic_store(&app.exit_code, exit_code_for(.Menu_Action))

	shutdown_sequence(&app) // one pass releases everything

	record, found := app.task_records[info.id]
	testing.expect(t, found) // state outlives the task
	testing.expect_value(t, load_status(record), Task_Status.Cancelled)
	testing.expect(t, record.thread == nil) // joined + cleared
	testing.expect_value(t, len(app.watchers), 0)
	testing.expect_value(t, probe.watch_stops, 1) // watcher stopped at the seam, once
	testing.expect_value(t, len(app.shortcuts), 0)
	testing.expect_value(t, probe.shortcut_unbinds, 1) // shortcut unbound at the seam, once
	testing.expect_value(t, len(app.notification_by_server), 0)
	testing.expect_value(t, len(fs_auth_snapshot(&app, context.temp_allocator)), 0) // dropped grant revoked

	// The original exit reason/code survives the whole teardown; the sequence never transitions state.
	testing.expect_value(t, application_exit_reason(&app), Application_Exit_Reason.Menu_Action)
	testing.expect_value(t, sync.atomic_load(&app.exit_code), 0)
	testing.expect_value(t, app.state, Application_Status.Stopping)

	// A second pass is a safe no-op: nothing is released a second time (exactly-once at the seam).
	shutdown_sequence(&app)
	testing.expect_value(t, probe.watch_stops, 1)
	testing.expect_value(t, probe.shortcut_unbinds, 1)
}
