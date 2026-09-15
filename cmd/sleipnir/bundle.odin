package main

import "core:os"
import "core:strings"
import cfg "../../config"

// macOS `.app` bundling (0.5.0 macOS port, ticket 04). The Info.plist builder is a pure function so it is
// unit-tested on any host; run_build calls it only on Darwin (see build.odin). Signing / notarization is a
// documented follow-up, out of scope here.

// write_info_plist renders the bundle's Info.plist from the project config and writes it. Returns false on
// a write failure.
write_info_plist :: proc(path: string, c: cfg.Config, exe_name: string) -> bool {
	content := info_plist_content(c, exe_name)
	defer delete(content)
	return os.write_entire_file(path, transmute([]u8)content) == nil
}

// info_plist_content builds the Info.plist XML for the app bundle: the bundle identity (name, executable,
// identifier, version) macOS requires, plus CFBundleURLTypes for every declared deep-link scheme — the
// registration ticket 15's application:openURLs: delivery relies on. The bundle identifier alone is what a
// bundled app needs to request notification authorization (ticket 14); no extra key is required for that.
// The identifier/version/name are XML-escaped. Allocated in `allocator`.
info_plist_content :: proc(c: cfg.Config, exe_name: string, allocator := context.allocator) -> string {
	version := c.version != "" ? c.version : "0.0.0"
	b := strings.builder_make(allocator)
	strings.write_string(&b, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	strings.write_string(&b, "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n")
	strings.write_string(&b, "<plist version=\"1.0\">\n<dict>\n")
	plist_kv(&b, "CFBundleName", c.product_name)
	plist_kv(&b, "CFBundleDisplayName", c.product_name)
	plist_kv(&b, "CFBundleExecutable", exe_name)
	plist_kv(&b, "CFBundleIdentifier", c.identifier)
	plist_kv(&b, "CFBundleShortVersionString", version)
	plist_kv(&b, "CFBundleVersion", version)
	plist_kv(&b, "CFBundleInfoDictionaryVersion", "6.0")
	plist_kv(&b, "CFBundlePackageType", "APPL")
	// CFBundleURLTypes — one URL type carrying the app's declared deep-link schemes. Omitted entirely when
	// the app declares none, so the plist stays minimal (ticket 15 delivers links for these schemes).
	if len(c.capabilities.deep_link_schemes) > 0 {
		strings.write_string(&b, "\t<key>CFBundleURLTypes</key>\n\t<array>\n\t\t<dict>\n")
		strings.write_string(&b, "\t\t\t<key>CFBundleURLName</key>\n\t\t\t<string>")
		write_xml_escaped(&b, c.identifier)
		strings.write_string(&b, "</string>\n")
		strings.write_string(&b, "\t\t\t<key>CFBundleURLSchemes</key>\n\t\t\t<array>\n")
		for scheme in c.capabilities.deep_link_schemes {
			strings.write_string(&b, "\t\t\t\t<string>")
			write_xml_escaped(&b, scheme)
			strings.write_string(&b, "</string>\n")
		}
		strings.write_string(&b, "\t\t\t</array>\n\t\t</dict>\n\t</array>\n")
	}
	strings.write_string(&b, "</dict>\n</plist>\n")
	return strings.to_string(b)
}

// plist_kv writes one <key>…</key><string>…</string> pair (the value XML-escaped).
@(private)
plist_kv :: proc(b: ^strings.Builder, key, value: string) {
	strings.write_string(b, "\t<key>")
	strings.write_string(b, key) // keys are fixed literals, never user input
	strings.write_string(b, "</key>\n\t<string>")
	write_xml_escaped(b, value)
	strings.write_string(b, "</string>\n")
}

// write_xml_escaped writes `s` with the five XML metacharacters replaced by entities, so a config value
// with an `&` or `<` cannot break the plist (or inject markup).
@(private)
write_xml_escaped :: proc(b: ^strings.Builder, s: string) {
	for r in s {
		switch r {
		case '&':
			strings.write_string(b, "&amp;")
		case '<':
			strings.write_string(b, "&lt;")
		case '>':
			strings.write_string(b, "&gt;")
		case '"':
			strings.write_string(b, "&quot;")
		case '\'':
			strings.write_string(b, "&apos;")
		case:
			strings.write_rune(b, r)
		}
	}
}
