package build

// Optional build helper.
//
// SCAFFOLD: the canonical build steps live in the Makefile and README for now.
// A native Odin build wrapper can grow here later, but AGENTS.md warns against
// a large CLI in the POC — keep it thin.
//
//   Development:
//     npm --prefix frontend run dev
//     odin run examples/hello
//
//   Production:
//     npm --prefix frontend run build
//     odin run tools/asset_generator -- frontend/dist generated/assets_generated.odin
//     odin build examples/hello -out:sleipnir-hello
