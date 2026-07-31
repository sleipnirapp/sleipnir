package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Task runtime units (tasks.odin, S2). These live inside the runtime package so
// they can join worker threads and free task records through the package-private
// shutdown helpers — no WebView is opened, and the app stays in .Created so the
// worker's lifecycle emits are safely dropped (emit only delivers while Running).

@(private = "file")
Task_Probe :: struct {
	ran:  int, // atomic: incremented once by the handler
	stop: bool, // atomic: the cancel-loop handler spins until this or cancellation
}

@(private = "file")
Count_Result :: struct {
	value: int `json:"value"`,
}

// A trivial task that records that it ran and returns a typed result.
@(private = "file")
completing_task :: proc(ctx: ^Task_Context, req: struct {}) -> (Count_Result, Command_Error) {
	probe := state(ctx, Task_Probe)
	sync.atomic_add(&probe.ran, 1)
	return Count_Result{value = 42}, {}
}

// A task that spins until cancellation is requested, then aborts cooperatively.
@(private = "file")
cancellable_task :: proc(ctx: ^Task_Context, req: struct {}) -> (Count_Result, Command_Error) {
	for !task_cancelled(ctx) {
		time.sleep(time.Millisecond)
	}
	return {}, task_cancelled_error()
}

@(private = "file")
new_task_test_app :: proc() -> App {
	return App {
		commands = make(map[string]Command_Entry),
		capabilities = make(map[string]Capability_Entry),
		tasks = make(map[string]Task_Entry),
		task_records = make(map[string]^Task_Record),
		// Worker threads allocate their result through this allocator, so it must be
		// thread-safe: use the process heap, not the test's per-test tracking
		// allocator (which is single-threaded and would race the worker).
		allocator = runtime.default_context().allocator,
	}
}

@(private = "file")
free_task_test_app :: proc(app: ^App) {
	shutdown_tasks(app) // cancel + join any still-running worker
	free_task_records(app)
	delete(app.commands)
	delete(app.capabilities)
	delete(app.tasks)
	delete(app.task_records)
}

@(private = "file")
start_task :: proc(app: ^App, name: string) -> (Task_Info, bool) {
	payload := strings.concatenate({`{"name":"`, name, `"}`}, context.temp_allocator)
	resp := dispatch(app, Request{id = "s", command = TASK_START, payload = payload})
	if !resp.ok {
		return {}, false
	}
	info: Task_Info
	json.unmarshal_string(resp.payload, &info, allocator = context.temp_allocator)
	return info, true
}

@(private = "file")
wait_terminal :: proc(app: ^App, id: string) -> Task_Status {
	for _ in 0 ..< 3000 {
		record, found := app.task_records[id]
		if found {
			s := load_status(record)
			if s == .Completed || s == .Failed || s == .Cancelled {
				return s
			}
		}
		time.sleep(time.Millisecond)
	}
	return load_status(app.task_records[id])
}

@(test)
task_starts_and_completes :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)
	probe := Task_Probe{}
	app.user_state = &probe
	register_task(&app, "test:count", completing_task)

	info, ok := start_task(&app, "test:count")
	testing.expect(t, ok)
	testing.expect_value(t, info.name, "test:count")
	testing.expect(t, info.id != "")

	status := wait_terminal(&app, info.id)
	testing.expect_value(t, status, Task_Status.Completed)
	testing.expect_value(t, sync.atomic_load(&probe.ran), 1)
	// The typed result is retained on the record for tasks.get / the completed event.
	testing.expect_value(t, app.task_records[info.id].result, `{"value":42}`)
}

@(test)
task_get_reports_status :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)
	probe := Task_Probe{}
	app.user_state = &probe
	register_task(&app, "test:count", completing_task)

	info, _ := start_task(&app, "test:count")
	wait_terminal(&app, info.id)

	resp := dispatch(&app, Request{id = "g", command = TASK_GET, payload = strings.concatenate({`{"taskId":"`, info.id, `"}`}, context.temp_allocator)})
	testing.expect(t, resp.ok)
	got: Task_Info
	json.unmarshal_string(resp.payload, &got, allocator = context.temp_allocator)
	testing.expect_value(t, got.status, "completed")
}

@(test)
task_cancel_marks_cancelled :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)
	register_task(&app, "test:spin", cancellable_task)

	info, ok := start_task(&app, "test:spin")
	testing.expect(t, ok)

	resp := dispatch(&app, Request{id = "c", command = TASK_CANCEL, payload = strings.concatenate({`{"taskId":"`, info.id, `"}`}, context.temp_allocator)})
	testing.expect(t, resp.ok)

	status := wait_terminal(&app, info.id)
	testing.expect_value(t, status, Task_Status.Cancelled)
}

@(test)
register_task_refuses_reserved_namespace :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)

	register_task(&app, "sleipnir:task:evil", completing_task)
	testing.expect_value(t, len(app.tasks), 0)
}

@(test)
task_start_unknown_is_not_found :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)

	resp := dispatch(&app, Request{id = "s", command = TASK_START, payload = `{"name":"nope"}`})
	testing.expect(t, !resp.ok)
	err, is_err := resp.error.?
	testing.expect(t, is_err)
	testing.expect_value(t, err.code, "TASK_NOT_FOUND")
}

@(test)
task_cancel_after_finish_is_already_finished :: proc(t: ^testing.T) {
	app := new_task_test_app()
	defer free_task_test_app(&app)
	probe := Task_Probe{}
	app.user_state = &probe
	register_task(&app, "test:count", completing_task)

	info, _ := start_task(&app, "test:count")
	wait_terminal(&app, info.id)

	resp := dispatch(&app, Request{id = "c", command = TASK_CANCEL, payload = strings.concatenate({`{"taskId":"`, info.id, `"}`}, context.temp_allocator)})
	testing.expect(t, !resp.ok)
	err, _ := resp.error.?
	testing.expect_value(t, err.code, "TASK_ALREADY_FINISHED")
}
