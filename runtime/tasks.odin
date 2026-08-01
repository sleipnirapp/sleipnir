package sleipnir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"

// Background task runtime (ticket S2, docs/tasks.md). A minimal way to run BLOCKING
// work off the UI thread: one OS thread per started task (no pool, no queue, no
// scheduler — the smallest thing that satisfies the one real workflow, Notes
// import). Tasks are registered in Odin by name and controlled from TypeScript
// through reserved `sleipnir:task:*` commands.
//
// Lifecycle is delivered over the EXISTING thread-safe `emit` channel as reserved
// runtime events (`sleipnir:task:started|progress|completed|failed|cancelled`) —
// no new dispatch primitive (prompt §12). The worker never touches the WebView
// directly; it only emits.
//
// Shutdown cancels every running task and JOINS its worker before app state is
// freed — the F3 "state outlives tasks" guarantee (see run() and shutdown_tasks).

Task_Status :: enum u32 {
	Pending   = 0,
	Running,
	Completed,
	Failed,
	Cancelled,
}

// The wire string for a status — the lowercase names the TypeScript Task type uses.
// A small explicit table (not enum reflection) because the wire spelling is
// lowercase while Odin members are Capitalized.
@(private)
task_status_string :: proc(s: Task_Status) -> string {
	switch s {
	case .Pending:
		return "pending"
	case .Running:
		return "running"
	case .Completed:
		return "completed"
	case .Failed:
		return "failed"
	case .Cancelled:
		return "cancelled"
	}
	return "pending"
}

// A task handler is an ordinary typed Odin proc, like a command, but over the
// privileged Task_Context and run on a worker thread. A normal return completes the
// task; returning an error with code TASK_CANCELLED marks it cancelled, any other
// error marks it failed.
Task_Adapter :: proc(handler: rawptr, ctx: ^Task_Context, request_json: string) -> (result: string, err: Maybe(Command_Error))

// A registered task. req_info/res_info are captured at registration (F2) for the
// contract; dispatch of a start only ever uses handler + adapter.
Task_Entry :: struct {
	handler:  rawptr,
	adapter:  Task_Adapter,
	req_info: ^runtime.Type_Info,
	res_info: ^runtime.Type_Info,
}

// Live/terminal state for one started task. Heap-owned by app.allocator; retained
// for the session (no persistence) so tasks.get/list can report it after the
// worker exits. status and cancel are read/written atomically across the worker
// and the UI thread.
Task_Record :: struct {
	id:           string,        // "task-<n>", app.allocator
	name:         string,        // registered task name, app.allocator
	status:       Task_Status,   // atomic
	cancel:       u32,           // atomic: 0 = running, 1 = cancellation requested
	entry:        Task_Entry,
	request_json: string,        // raw inner request JSON, app.allocator
	result:       string,        // marshalled Res once completed, app.allocator
	error:        Command_Error, // code/message once failed (heap-cloned)
	thread:       ^thread.Thread,
	app:          ^App,
}

// The per-task handler context. Carries the app-owned state (F3) and the controls
// a handler needs: poll for cancellation and report progress. It deliberately does
// NOT expose ^App — progress/cancel go through the accessors below.
Task_Context :: struct {
	id:         string,
	user_state: rawptr,
	record:     ^Task_Record,
	// The owning application. A task body that performs capability-gated filesystem
	// work (the Notes import reads through a temporary authorization) passes this to
	// the filesystem package, which needs the app's scopes and auth store. Progress
	// and cancellation still go through the accessors above, not through `app`.
	app:        ^App,
}

// Whether cancellation has been requested. A cooperative handler polls this and
// returns early (with a normal report, or with a TASK_CANCELLED error).
task_cancelled :: proc(ctx: ^Task_Context) -> bool {
	return sync.atomic_load(&ctx.record.cancel) != 0
}

// Report progress from a running task. Emits a `sleipnir:task:progress` event; a
// total of 0 and an empty message are omitted-by-convention on the frontend. Safe
// from the worker thread (emit is thread-safe).
task_progress :: proc(ctx: ^Task_Context, current: int, total: int = 0, message: string = "") {
	emit(ctx.record.app, TASK_EVENT_PROGRESS, Task_Progress_Event {
		task_id = ctx.id,
		current = current,
		total   = total,
		message = message,
	})
}

// Construct a TASK_CANCELLED error for a handler that chooses to abort on cancel.
task_cancelled_error :: proc(message := "task cancelled") -> Command_Error {
	return runtime_error(.TASK_CANCELLED, message)
}

// Register a task handler under `name`. Created-only and duplicate-name refused,
// like command()/capability(). Only registered tasks are startable (prompt §11).
register_task :: proc(
	app: ^App,
	name: string,
	handler: proc(ctx: ^Task_Context, req: $Req) -> ($Res, Command_Error),
) {
	if sync.atomic_load(&app.state) != .Created {
		fmt.eprintfln("[sleipnir] task %q ignored: register tasks before run()", name)
		return
	}
	// The reserved sleipnir: namespace belongs to the runtime (the sleipnir:task:*
	// control commands and events); an application task may not claim it, matching
	// command()/register_event()'s reserved-namespace guard.
	if !app.internal_registration && is_reserved_name(name) {
		fmt.eprintfln("[sleipnir] task %q ignored: RESERVED_NAMESPACE (the %q prefix is reserved)", name, RESERVED_PREFIX)
		return
	}
	if name in app.tasks {
		fmt.eprintfln("[sleipnir] task %q ignored: DUPLICATE_TASK", name)
		return
	}

	adapter :: proc(h: rawptr, ctx: ^Task_Context, request_json: string) -> (string, Maybe(Command_Error)) {
		typed := cast(proc(ctx: ^Task_Context, req: Req) -> (Res, Command_Error))(h)

		req: Req
		if request_json != "" {
			if err := json.unmarshal_string(request_json, &req, allocator = context.temp_allocator); err != nil {
				return "", runtime_error(.INVALID_TASK_REQUEST, "could not decode the task request payload")
			}
		}

		res, terr := typed(ctx, req)
		if terr.code != "" {
			return "", terr
		}
		// The result must outlive the worker (tasks.get + the completed event), so
		// marshal into the persistent context.allocator the worker installs.
		data, merr := json.marshal(res, allocator = context.allocator)
		if merr != nil {
			return "", runtime_error(.SERIALIZATION_FAILED, "could not encode the task result payload")
		}
		return string(data), nil
	}

	app.tasks[name] = Task_Entry {
		handler  = rawptr(handler),
		adapter  = adapter,
		req_info = type_info_of(Req),
		res_info = type_info_of(Res),
	}
}

// --- Reserved control commands ------------------------------------------------

TASK_START :: "sleipnir:task:start"
TASK_GET :: "sleipnir:task:get"
TASK_LIST :: "sleipnir:task:list"
TASK_CANCEL :: "sleipnir:task:cancel"

TASK_EVENT_STARTED :: "sleipnir:task:started"
TASK_EVENT_PROGRESS :: "sleipnir:task:progress"
TASK_EVENT_COMPLETED :: "sleipnir:task:completed"
TASK_EVENT_FAILED :: "sleipnir:task:failed"
TASK_EVENT_CANCELLED :: "sleipnir:task:cancelled"

// Wire shapes for the control commands and lifecycle events.
Task_Info :: struct {
	id:     string `json:"id"`,
	name:   string `json:"name"`,
	status: string `json:"status"`,
}
Task_Start_Request :: struct {
	name:    string     `json:"name"`,
	request: json.Value `json:"request"`, // the task's own Req, forwarded verbatim
}
Task_Id_Request :: struct {
	task_id: string `json:"taskId"`,
}
Task_List_Response :: struct {
	tasks: []Task_Info `json:"tasks"`,
}
Task_Progress_Event :: struct {
	task_id: string `json:"taskId"`,
	current: int    `json:"current"`,
	total:   int    `json:"total"`,
	message: string `json:"message"`,
}

// Whether a command name is one of the reserved task-control commands. dispatch()
// routes these to handle_task_command, which (unlike an app command handler) needs
// the ^App to reach the task registry and spawn worker threads.
@(private)
is_task_command :: proc(name: string) -> bool {
	return name == TASK_START || name == TASK_GET || name == TASK_LIST || name == TASK_CANCEL
}

@(private)
handle_task_command :: proc(app: ^App, request: Request) -> Response {
	switch request.command {
	case TASK_START:
		return task_start(app, request)
	case TASK_GET:
		return task_get(app, request)
	case TASK_LIST:
		return task_list(app, request)
	case TASK_CANCEL:
		return task_cancel(app, request)
	}
	return error_response(request.id, request.command, runtime_error(.UNKNOWN_COMMAND, "unknown task command"))
}

@(private)
task_start :: proc(app: ^App, request: Request) -> Response {
	// No new task may start once shutdown has begun (prompt §1/§30). `>= .Stopping` is an
	// ordinal check on the lifecycle enum: Stopping, Stopped and Destroyed all refuse.
	if sync.atomic_load(&app.state) >= .Stopping {
		return error_response(request.id, request.command, runtime_error(.RUNTIME_SHUTTING_DOWN, "the runtime is shutting down"))
	}

	// Parse the start envelope by hand: it carries a `name` plus a `request` subtree
	// of the task's OWN request type, which we forward verbatim. A struct with a
	// json.Value field cannot be unmarshalled, so read the object directly.
	value, perr := json.parse_string(request.payload, allocator = context.temp_allocator)
	obj, is_obj := value.(json.Object)
	if perr != .None || !is_obj {
		return error_response(request.id, request.command, runtime_error(.INVALID_TASK_REQUEST, "the task start request must be a JSON object"))
	}
	name_value, has_name := obj["name"]
	name, is_name := name_value.(json.String)
	if !has_name || !is_name {
		return error_response(request.id, request.command, runtime_error(.INVALID_TASK_REQUEST, "the task start request is missing its name"))
	}
	entry, found := app.tasks[string(name)]
	if !found {
		return error_response(request.id, request.command, runtime_error(.TASK_NOT_FOUND, fmt.tprintf("no task registered under %q", string(name))))
	}

	// Re-serialise the forwarded request subtree to raw JSON the adapter can decode.
	request_json := ""
	if req_value, has_req := obj["request"]; has_req {
		if text, uerr := json.unparse(req_value, allocator = context.temp_allocator); uerr == nil {
			request_json = text
		}
	}

	sync.mutex_lock(&app.task_mutex)
	app.next_task_id += 1
	id := fmt.aprintf("task-%d", app.next_task_id, allocator = app.allocator)
	record := new(Task_Record, app.allocator)
	record.id = id
	record.name = strings.clone(string(name), app.allocator)
	record.status = .Pending
	record.entry = entry
	record.request_json = strings.clone(request_json, app.allocator)
	record.app = app
	app.task_records[id] = record
	sync.mutex_unlock(&app.task_mutex)

	// thread.create allocates the ^Thread with context.allocator. task_start runs
	// inside on_invoke, whose context.allocator is the per-invocation temp arena
	// (freed when on_invoke returns) — so the handle MUST be allocated from the app
	// allocator, which outlives the worker, or it would be freed while the worker
	// still runs. Every other persistent allocation here already uses app.allocator;
	// this is the one that inherits the context. shutdown/free destroy it with the
	// same allocator.
	t: ^thread.Thread
	{
		context.allocator = app.allocator
		t = thread.create(run_task_worker)
	}
	t.data = rawptr(record)
	record.thread = t
	thread.start(t)

	info := Task_Info{id = id, name = record.name, status = task_status_string(load_status(record))}
	return ok_task_response(request.id, request.command, info)
}

@(private)
task_get :: proc(app: ^App, request: Request) -> Response {
	req: Task_Id_Request
	if request.payload != "" {
		json.unmarshal_string(request.payload, &req, allocator = context.temp_allocator)
	}
	sync.mutex_lock(&app.task_mutex)
	record, found := app.task_records[req.task_id]
	sync.mutex_unlock(&app.task_mutex)
	if !found {
		return error_response(request.id, request.command, runtime_error(.TASK_NOT_FOUND, "no such task"))
	}
	info := Task_Info{id = record.id, name = record.name, status = task_status_string(load_status(record))}
	return ok_task_response(request.id, request.command, info)
}

@(private)
task_list :: proc(app: ^App, request: Request) -> Response {
	sync.mutex_lock(&app.task_mutex)
	infos := make([]Task_Info, len(app.task_records), context.temp_allocator)
	i := 0
	for _, record in app.task_records {
		infos[i] = Task_Info{id = record.id, name = record.name, status = task_status_string(load_status(record))}
		i += 1
	}
	sync.mutex_unlock(&app.task_mutex)
	return ok_task_response(request.id, request.command, Task_List_Response{tasks = infos})
}

@(private)
task_cancel :: proc(app: ^App, request: Request) -> Response {
	req: Task_Id_Request
	if request.payload != "" {
		json.unmarshal_string(request.payload, &req, allocator = context.temp_allocator)
	}
	sync.mutex_lock(&app.task_mutex)
	record, found := app.task_records[req.task_id]
	sync.mutex_unlock(&app.task_mutex)
	if !found {
		return error_response(request.id, request.command, runtime_error(.TASK_NOT_FOUND, "no such task"))
	}
	status := load_status(record)
	if status == .Completed || status == .Failed || status == .Cancelled {
		return error_response(request.id, request.command, runtime_error(.TASK_ALREADY_FINISHED, "task has already finished"))
	}
	// Cooperative: set the flag; the handler observes it via task_cancelled and
	// returns. Repeated cancel is safe (idempotent store).
	sync.atomic_store(&record.cancel, 1)
	info := Task_Info{id = record.id, name = record.name, status = task_status_string(load_status(record))}
	return ok_task_response(request.id, request.command, info)
}

// --- Worker -------------------------------------------------------------------

@(private)
run_task_worker :: proc(t: ^thread.Thread) {
	record := (^Task_Record)(t.data)
	app := record.app
	// Establish a clean per-thread context (its own temp arena) and persist the
	// marshalled result in the app allocator so it outlives the worker. The app
	// allocator must be thread-safe — it is the process heap in production.
	context = runtime.default_context()
	context.allocator = app.allocator

	sync.atomic_store(&record.status, Task_Status.Running)
	emit(app, TASK_EVENT_STARTED, Task_Info{id = record.id, name = record.name, status = "running"})

	tctx := Task_Context{id = record.id, user_state = app.user_state, record = record, app = app}
	result, err := record.entry.adapter(record.entry.handler, &tctx, record.request_json)

	if e, is_err := err.?; is_err {
		if e.code == error_code_string(.TASK_CANCELLED) {
			sync.atomic_store(&record.status, Task_Status.Cancelled)
			emit(app, TASK_EVENT_CANCELLED, Task_Info{id = record.id, name = record.name, status = "cancelled"})
		} else {
			record.error = clone_command_error(e, app.allocator)
			sync.atomic_store(&record.status, Task_Status.Failed)
			emit(app, TASK_EVENT_FAILED, Task_Failed_Event{task_id = record.id, error = wire_error(record.error)})
		}
		return
	}

	record.result = result
	sync.atomic_store(&record.status, Task_Status.Completed)
	emit(app, TASK_EVENT_COMPLETED, task_completed_event(record))
}

// The completed event carries the typed result embedded as a JSON value. Parse the
// marshalled result string once so emit can re-marshal it as a value (not a quoted
// string). A non-JSON result degrades to null rather than corrupting the event.
@(private)
task_completed_event :: proc(record: ^Task_Record) -> Task_Completed_Event {
	value: json.Value
	if record.result != "" {
		if v, perr := json.parse_string(record.result, allocator = context.temp_allocator); perr == .None {
			value = v
		}
	}
	return Task_Completed_Event{task_id = record.id, result = value}
}

Task_Failed_Event :: struct {
	task_id: string    `json:"taskId"`,
	error:   Wire_Error `json:"error"`,
}
Task_Completed_Event :: struct {
	task_id: string     `json:"taskId"`,
	result:  json.Value `json:"result"`,
}
Wire_Error :: struct {
	code:    string     `json:"code"`,
	message: string     `json:"message"`,
	details: json.Value `json:"details"`,
}

@(private)
wire_error :: proc(e: Command_Error) -> Wire_Error {
	return Wire_Error{code = e.code, message = e.message, details = e.details}
}

// --- Shutdown & cleanup -------------------------------------------------------

// Cancel every running task and join its worker thread. Called from run() during
// Closing, before the caller frees app state (X6). Idempotent-safe: threads are
// destroyed and nil'd, so a later free_task_records does not touch them again.
@(private)
shutdown_tasks :: proc(app: ^App) {
	sync.mutex_lock(&app.task_mutex)
	threads := make([dynamic]^thread.Thread, 0, len(app.task_records), context.temp_allocator)
	records := make([dynamic]^Task_Record, 0, len(app.task_records), context.temp_allocator)
	for _, record in app.task_records {
		if load_status(record) == .Running || load_status(record) == .Pending {
			sync.atomic_store(&record.cancel, 1)
		}
		if record.thread != nil {
			append(&threads, record.thread)
			append(&records, record)
		}
	}
	sync.mutex_unlock(&app.task_mutex)

	// thread.destroy frees the ^Thread with context.allocator, so it must match the
	// app allocator the handle was created from (see task_start).
	context.allocator = app.allocator
	for t, i in threads {
		thread.join(t)
		thread.destroy(t)
		records[i].thread = nil
	}
}

// Free every task record and any still-attached thread (the no-run() path). Called
// from free_app_memory after the maps are otherwise unused.
@(private)
free_task_records :: proc(app: ^App) {
	// thread.destroy frees the ^Thread with context.allocator; match the app
	// allocator the handle was created from (see task_start).
	context.allocator = app.allocator
	for _, record in app.task_records {
		if record.thread != nil {
			thread.join(record.thread)
			thread.destroy(record.thread)
			record.thread = nil
		}
		delete(record.id, app.allocator)
		delete(record.name, app.allocator)
		delete(record.request_json, app.allocator)
		if record.result != "" {
			delete(record.result, app.allocator)
		}
		free_command_error(record.error, app.allocator)
		free(record, app.allocator)
	}
}

// --- helpers ------------------------------------------------------------------

@(private)
load_status :: proc(record: ^Task_Record) -> Task_Status {
	return sync.atomic_load(&record.status)
}

@(private)
ok_task_response :: proc(id, operation: string, payload: $T) -> Response {
	data, err := json.marshal(payload, allocator = context.temp_allocator)
	if err != nil {
		return error_response(id, operation, runtime_error(.SERIALIZATION_FAILED, "could not encode the task response"))
	}
	return Response{id = id, type = "response", ok = true, payload = string(data)}
}

@(private)
clone_command_error :: proc(e: Command_Error, allocator: runtime.Allocator) -> Command_Error {
	return Command_Error {
		code    = strings.clone(e.code, allocator),
		message = strings.clone(e.message, allocator),
		details = nil, // details are temp-allocated by the handler; not retained post-worker
	}
}

@(private)
free_command_error :: proc(e: Command_Error, allocator: runtime.Allocator) {
	if e.code != "" {
		delete(e.code, allocator)
	}
	if e.message != "" {
		delete(e.message, allocator)
	}
}
