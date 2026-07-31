package sleipnir

// Shared contract types that need a single home across the runtime, the native
// capabilities and the contract generator (tickets S6 / C1).

// Binary payload on the RPC wire (ticket S6, docs/filesystem.md). A distinct
// string whose content is standard base64: it marshals as a plain JSON string (no
// custom marshaller, no reflection on the dispatch path), and the contract type
// system (C1) recognizes the distinct type by name to map it to `Uint8Array` in
// generated TypeScript, with the base64 <-> bytes conversion hidden in the
// generated wrapper. A bare `[]u8` is rejected as a contract field precisely so
// binary data rides this type rather than bloating into a JSON number array.
//
// Deviation note: the design doc described `Bytes` as `distinct []u8`; it is a
// `distinct string` here because Odin's core:encoding/json has no marshalling hook
// that could base64-encode a byte slice, and a distinct string keeps the base64
// text on the wire with zero hot-path machinery. The observable contract (base64
// on the wire, `Uint8Array` in TS) is unchanged.
Bytes :: distinct string
