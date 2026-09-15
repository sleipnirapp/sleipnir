package main

import "core:strings"
import "core:testing"
import cfg "../../config"

// Unit tests for the macOS Info.plist builder (bundle.odin). Pure string logic, so they run on any host.

@(test)
info_plist_has_bundle_identity :: proc(t: ^testing.T) {
	c := cfg.Config {
		product_name = "Sleipnir Hello",
		identifier   = "dev.sleipnir.hello",
		version      = "0.5.0-alpha",
	}
	out := info_plist_content(c, "sleipnir-hello")
	defer delete(out)

	testing.expect(t, strings.contains(out, "<key>CFBundleIdentifier</key>\n\t<string>dev.sleipnir.hello</string>"), "identifier present")
	testing.expect(t, strings.contains(out, "<key>CFBundleExecutable</key>\n\t<string>sleipnir-hello</string>"), "executable present")
	testing.expect(t, strings.contains(out, "<key>CFBundleName</key>\n\t<string>Sleipnir Hello</string>"), "name present")
	testing.expect(t, strings.contains(out, "<key>CFBundleShortVersionString</key>\n\t<string>0.5.0-alpha</string>"), "version present")
	testing.expect(t, strings.contains(out, "<key>CFBundlePackageType</key>\n\t<string>APPL</string>"), "package type APPL")
	// No deep-link schemes declared -> no CFBundleURLTypes block.
	testing.expect(t, !strings.contains(out, "CFBundleURLTypes"), "no URL types when no schemes declared")
}

@(test)
info_plist_version_falls_back :: proc(t: ^testing.T) {
	c := cfg.Config {
		product_name = "App",
		identifier   = "com.example.app",
		version      = "", // optional; unset
	}
	out := info_plist_content(c, "app")
	defer delete(out)
	testing.expect(t, strings.contains(out, "<key>CFBundleVersion</key>\n\t<string>0.0.0</string>"), "version falls back to 0.0.0")
}

@(test)
info_plist_declares_deep_link_url_types :: proc(t: ^testing.T) {
	c := cfg.Config {
		product_name = "App",
		identifier   = "com.example.app",
	}
	c.capabilities.deep_link_schemes = {"myapp", "myapp-alt"}
	out := info_plist_content(c, "app")
	defer delete(out)
	testing.expect(t, strings.contains(out, "CFBundleURLTypes"), "URL types block present")
	testing.expect(t, strings.contains(out, "<string>myapp</string>"), "first scheme present")
	testing.expect(t, strings.contains(out, "<string>myapp-alt</string>"), "second scheme present")
	testing.expect(t, strings.contains(out, "<key>CFBundleURLName</key>\n\t\t\t<string>com.example.app</string>"), "URL name is the bundle id")
}

@(test)
info_plist_xml_escapes_values :: proc(t: ^testing.T) {
	c := cfg.Config {
		product_name = "A & B <co>",
		identifier   = "com.example.app",
	}
	out := info_plist_content(c, "app")
	defer delete(out)
	testing.expect(t, strings.contains(out, "A &amp; B &lt;co&gt;"), "metacharacters escaped")
	testing.expect(t, !strings.contains(out, "A & B <co>"), "raw metacharacters not present")
}
