package sleipnir

// The JSON RPC protocol shared by JavaScript and Odin. This is the contract;
// keep it deterministic, versionable and backwards compatible (see AGENTS.md).
//
// SCAFFOLD: types are defined; JSON parse/serialise bodies are TODO. These are
// pure and unit-testable, so they are a natural first implementation milestone.

Request :: struct {
	id:      string,
	type:    string, // "invoke"
	command: string,
	payload: string, // raw JSON, decoded per-command
}

Protocol_Error :: struct {
	code:    string,
	message: string,
}

Response :: struct {
	id:      string,
	type:    string, // "response"
	ok:      bool,
	payload: string, // raw JSON
	error:   Maybe(Protocol_Error),
}

// Parse an incoming JavaScript message. Must never crash on malformed input.
parse_request :: proc(data: string) -> (request: Request, ok: bool) {
	// TODO: decode with core:encoding/json; return ok=false on malformed input.
	return {}, false
}

// Serialise a successful or error response to JSON.
serialize_response :: proc(response: Response) -> (data: string, ok: bool) {
	// TODO: encode with core:encoding/json.
	return "", false
}
