package filesystem

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "../../runtime"

// Headless security units for the scoped filesystem capability (prompt §24). Every
// case exercises the real resolution algorithm against a real temporary directory:
// scope containment, traversal, normalization, selected file vs. directory grants,
// sibling/parent denial, symlink escape, binary round-trip, listing, missing and
// invalid paths, and revoke. No GUI, no native link.
//
// Path helpers allocate in the temp arena so the cases stay free of per-string
// cleanup; make_temp_dir's directory is the one real allocation each test frees.

@(private = "file")
tjoin :: proc(elems: []string) -> string {
	s, _ := filepath.join(elems, context.temp_allocator)
	return s
}

@(private = "file")
tcat :: proc(elems: []string) -> string {
	s, _ := strings.concatenate(elems, context.temp_allocator)
	return s
}

@(private = "file")
twrite :: proc(path, data: string) {
	_ = os.write_entire_file_from_string(path, data)
}

// test_app builds a runtime.App backed by the test allocator, with the given
// static read/write scopes and identifier. Free it with free_test_app.
@(private = "file")
test_app :: proc(read_scopes: []string = nil, write_scopes: []string = nil, identifier := "") -> ^runtime.App {
	app := new(runtime.App)
	app.allocator = context.allocator
	app.fs_auth = make(map[string]runtime.Fs_Auth_Entry)
	app.capability_config = runtime.Capability_Config {
		fs_read  = read_scopes,
		fs_write = write_scopes,
	}
	app.config.identifier = identifier
	return app
}

@(private = "file")
free_test_app :: proc(app: ^runtime.App) {
	runtime.fs_auth_revoke_all(app)
	delete(app.fs_auth)
	free(app)
}

// make_temp_dir creates a unique temp directory and returns its canonical path.
@(private = "file")
make_temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "slp-fs-*", context.temp_allocator)
	testing.expect_value(t, err, os.ERROR_NONE)
	// Canonicalize so comparisons against realpath'd targets match (the temp root can
	// itself be a symlink, e.g. /tmp).
	canonical, cerr := os.get_absolute_path(dir, context.allocator)
	testing.expect(t, cerr == nil)
	return canonical
}

// error_string mirrors runtime.error_code_string for the wire codes the tests
// assert on.
@(private = "file")
error_string :: proc(code: runtime.Error_Code) -> string {
	return runtime.error_code_string(code)
}

@(test)
authorized_write_and_read_round_trip :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir}, write_scopes = {dir})
	defer free_test_app(app)

	path := tjoin({dir, "note.txt"})
	werr := write_text(app, path, "hello")
	testing.expect_value(t, werr.code, "")

	content, rerr := read_text(app, path)
	testing.expect_value(t, rerr.code, "")
	testing.expect_value(t, content, "hello")
}

@(test)
read_denied_without_scope :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app()
	defer free_test_app(app)

	path := tjoin({dir, "secret.txt"})
	twrite(path, "x")
	_, err := read_text(app, path)
	testing.expect_value(t, err.code, error_string(.PATH_NOT_ALLOWED))
}

@(test)
write_denied_when_only_read_scope :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir})
	defer free_test_app(app)

	err := write_text(app, tjoin({dir, "note.txt"}), "nope")
	testing.expect_value(t, err.code, error_string(.PATH_NOT_ALLOWED))
}

@(test)
traversal_rejected :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir})
	defer free_test_app(app)

	_, err := read_text(app, tcat({dir, "/../escape.txt"}))
	testing.expect_value(t, err.code, error_string(.PATH_TRAVERSAL))
}

@(test)
relative_path_is_invalid :: proc(t: ^testing.T) {
	app := test_app(read_scopes = {"/tmp"})
	defer free_test_app(app)
	_, err := read_text(app, "relative/path.txt")
	testing.expect_value(t, err.code, error_string(.INVALID_PATH))
}

@(test)
normalizes_redundant_separators :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir}, write_scopes = {dir})
	defer free_test_app(app)

	twrite(tjoin({dir, "a.txt"}), "data")
	content, err := read_text(app, tcat({dir, "//./a.txt"}))
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, content, "data")
}

@(test)
selected_file_grant_denies_siblings :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {"$USER_SELECTED"})
	defer free_test_app(app)

	file := tjoin({dir, "chosen.txt"})
	twrite(file, "chosen")
	sibling := tjoin({dir, "other.txt"})
	twrite(sibling, "other")

	res, aerr := authorize_user_path(app, file, "read")
	testing.expect_value(t, aerr.code, "")
	testing.expect_value(t, res.kind, "file")

	_, ok_err := read_text(app, file)
	testing.expect_value(t, ok_err.code, "")
	_, sib_err := read_text(app, sibling)
	testing.expect_value(t, sib_err.code, error_string(.PATH_NOT_ALLOWED))
}

@(test)
selected_directory_grant_denies_parent :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	sub := tjoin({dir, "sub"})
	os.make_directory(sub)
	app := test_app(read_scopes = {"$USER_SELECTED"})
	defer free_test_app(app)

	res, aerr := authorize_user_path(app, sub, "read")
	testing.expect_value(t, aerr.code, "")
	testing.expect_value(t, res.kind, "directory")

	inner := tjoin({sub, "inner.txt"})
	twrite(inner, "in")
	_, in_err := read_text(app, inner)
	testing.expect_value(t, in_err.code, "")

	parent_file := tjoin({dir, "parent.txt"})
	twrite(parent_file, "p")
	_, up_err := read_text(app, parent_file)
	testing.expect_value(t, up_err.code, error_string(.PATH_NOT_ALLOWED))
}

@(test)
authorize_denied_without_user_selected_scope :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(write_scopes = {"$USER_SELECTED"})
	defer free_test_app(app)

	file := tjoin({dir, "f.txt"})
	twrite(file, "x")
	_, err := authorize_user_path(app, file, "read")
	testing.expect_value(t, err.code, error_string(.CAPABILITY_DENIED))
}

@(test)
revoke_removes_grant :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {"$USER_SELECTED"})
	defer free_test_app(app)

	file := tjoin({dir, "f.txt"})
	twrite(file, "x")
	res, _ := authorize_user_path(app, file, "read")

	_, before := read_text(app, file)
	testing.expect_value(t, before.code, "")

	revoke_user_path(app, res.id)
	_, after := read_text(app, file)
	testing.expect_value(t, after.code, error_string(.PATH_NOT_ALLOWED))

	// Repeated revoke and unknown-id revoke are safe no-ops.
	testing.expect_value(t, revoke_user_path(app, res.id).code, "")
	testing.expect_value(t, revoke_user_path(app, "auth-does-not-exist").code, "")
}

@(test)
symlink_escape_rejected :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	outside := make_temp_dir(t)
	defer os.remove_all(outside)
	defer delete(outside)

	secret := tjoin({outside, "secret.txt"})
	twrite(secret, "top secret")

	link := tjoin({dir, "link.txt"})
	testing.expect_value(t, os.symlink(secret, link), os.ERROR_NONE)

	app := test_app(read_scopes = {dir})
	defer free_test_app(app)

	_, err := read_text(app, link)
	testing.expect_value(t, err.code, error_string(.SYMLINK_ESCAPE))
}

@(test)
binary_round_trip :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir}, write_scopes = {dir})
	defer free_test_app(app)

	path := tjoin({dir, "blob.bin"})
	payload := []u8{0, 1, 2, 255, 128, 64}
	werr := write_bytes(app, path, payload)
	testing.expect_value(t, werr.code, "")
	got, rerr := read_bytes(app, path)
	testing.expect_value(t, rerr.code, "")
	testing.expect(t, slice.equal(got, payload))
}

@(test)
list_directory_reports_kinds :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir})
	defer free_test_app(app)

	twrite(tjoin({dir, "file.txt"}), "x")
	os.make_directory(tjoin({dir, "child"}))

	entries, err := list_directory(app, dir)
	testing.expect_value(t, err.code, "")
	testing.expect_value(t, len(entries), 2)
	kinds := make(map[string]string, context.temp_allocator)
	for e in entries {
		kinds[e.name] = e.kind
	}
	testing.expect_value(t, kinds["file.txt"], "file")
	testing.expect_value(t, kinds["child"], "directory")
}

@(test)
missing_path_reports_not_found :: proc(t: ^testing.T) {
	dir := make_temp_dir(t)
	defer os.remove_all(dir)
	defer delete(dir)
	app := test_app(read_scopes = {dir})
	defer free_test_app(app)

	path := tjoin({dir, "ghost.txt"})
	_, err := read_text(app, path)
	testing.expect_value(t, err.code, error_string(.PATH_NOT_FOUND))

	found, xerr := exists(app, path)
	testing.expect_value(t, xerr.code, "")
	testing.expect_value(t, found, false)
}

@(test)
app_data_variable_resolves_under_app_base :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		// macOS ignores XDG and resolves $APP_DATA under ~/Library/Application Support/<id> (0.5.0 port,
		// ticket 06). Assert the RESOLUTION against the real $HOME — no env mutation (so no parallel-test
		// race) and no IO into the user's real home. The read/write round-trip is exercised on the Linux
		// path below and by the identifier-scoped resolution shared with paths.getApplicationDirectories.
		home := os.get_env("HOME", context.temp_allocator)
		app := test_app(read_scopes = {"$APP_DATA/**"}, write_scopes = {"$APP_DATA/**"}, identifier = "com.example.test")
		defer free_test_app(app)
		got, err := resolve_app_root(app, .Data)
		testing.expect_value(t, err.code, "")
		testing.expect_value(t, got, tjoin({home, "Library", "Application Support", "com.example.test"}))
	} else {
		root := make_temp_dir(t)
		defer os.remove_all(root)
		defer delete(root)
		os.set_env("XDG_DATA_HOME", root)
		defer os.unset_env("XDG_DATA_HOME")

		app := test_app(read_scopes = {"$APP_DATA/**"}, write_scopes = {"$APP_DATA/**"}, identifier = "com.example.test")
		defer free_test_app(app)

		testing.expect_value(t, create_directory(app, "$APP_DATA").code, "")

		werr := write_text(app, "$APP_DATA/settings.json", "{}")
		testing.expect_value(t, werr.code, "")
		content, rerr := read_text(app, "$APP_DATA/settings.json")
		testing.expect_value(t, rerr.code, "")
		testing.expect_value(t, content, "{}")

		expected := tjoin({root, "com.example.test", "settings.json"})
		testing.expect(t, os.exists(expected))
	}
}

@(test)
app_data_denied_without_identifier :: proc(t: ^testing.T) {
	app := test_app(read_scopes = {"$APP_DATA/**"})
	defer free_test_app(app)
	_, err := read_text(app, "$APP_DATA/x.json")
	testing.expect_value(t, err.code, error_string(.CAPABILITY_UNAVAILABLE))
}
