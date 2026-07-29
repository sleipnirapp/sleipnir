package generated

// GENERATED FILE — do not edit by hand.
//
// Produced by tools/asset_generator from the Vite dist directory. The bytes
// are pulled in at compile time with #load; regenerate by re-running the tool.

Embedded_Asset :: struct {
	path:         string,
	content_type: string,
	data:         []u8,
}

ASSETS := []Embedded_Asset{
	{
		path         = "/assets/index-4gUG3cJb.js",
		content_type = "text/javascript",
		data         = #load("../frontend/dist/assets/index-4gUG3cJb.js"),
	},
	{
		path         = "/assets/index-CubarnmN.css",
		content_type = "text/css",
		data         = #load("../frontend/dist/assets/index-CubarnmN.css"),
	},
	{
		path         = "/index.html",
		content_type = "text/html",
		data         = #load("../frontend/dist/index.html"),
	},
}
