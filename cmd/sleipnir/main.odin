package main

import "core:fmt"
import "core:os"
import "core:strings"

// The `sleipnir` command-line tool. It orchestrates the understandable build
// steps a developer would otherwise run by hand (see AGENTS.md > CLI): it reads
// sleipnir.json, runs the configured frontend build, packs the frontend into the
// embedded asset archive, and compiles the native application. Every external
// command it runs is printed before it runs, and any failing step aborts with a
// clear message and a non-zero exit code.
//
// Subcommands:
//
//   sleipnir build [project]   Produce the standalone embedded executable.
//   sleipnir dev   [project]   Run the developer loop (dev server + watch/rebuild).
//
// `project` is an optional path to a sleipnir.json file or to the directory
// containing one; it defaults to ./sleipnir.json.

USAGE :: `sleipnir — build tool for Sleipnir applications

usage:
    sleipnir build    [project]           build the standalone embedded executable
    sleipnir dev      [project]           start the dev server, launch the app, and
                                          rebuild + restart it as Odin sources change
    sleipnir generate [project] [--check] regenerate the app's contract + TypeScript
                                          (--check: verify up-to-date, write nothing)
    sleipnir inspect  [project]           print the app's lifecycle, windows, tray, menus,
                                          capabilities, availability, configured policy
                                          (URL / deep-link / watch scopes), native APIs and
                                          long-lived resources

    project   path to a sleipnir.json file, or a directory containing one
              (default: ./sleipnir.json)
`

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprint(USAGE)
		os.exit(2)
	}

	switch os.args[1] {
	case "build":
		os.exit(run_build(project_arg("build")))
	case "dev":
		os.exit(run_dev(project_arg("dev")))
	case "generate":
		project, check, runtime_dir := generate_args()
		os.exit(run_generate(project, runtime_dir, check))
	case "inspect":
		os.exit(run_inspect(project_arg("inspect")))
	case "-h", "--help", "help":
		fmt.print(USAGE)
		os.exit(0)
	case:
		fmt.eprintfln("error: unknown command %q", os.args[1])
		fmt.eprint(USAGE)
		os.exit(2)
	}
}

// generate_args parses `sleipnir generate [project] [--check] [--runtime <dir>]`.
// Flags may appear in any order; the lone non-flag argument is the project path.
generate_args :: proc() -> (project: string, check: bool, runtime_dir: string) {
	project = "sleipnir.json"
	rest := os.args[2:]
	i := 0
	for i < len(rest) {
		arg := rest[i]
		switch {
		case arg == "--check":
			check = true
		case arg == "--runtime":
			if i + 1 >= len(rest) {
				fmt.eprintln("error: --runtime requires a directory argument")
				fmt.eprint(USAGE)
				os.exit(2)
			}
			i += 1
			runtime_dir = rest[i]
		case strings.has_prefix(arg, "-"):
			fmt.eprintfln("error: unknown generate flag %q", arg)
			fmt.eprint(USAGE)
			os.exit(2)
		case:
			project = arg
		}
		i += 1
	}
	return project, check, runtime_dir
}

// project_arg resolves the single optional project argument shared by `build`
// and `dev`: it defaults to ./sleipnir.json and rejects extra arguments with a
// usage error. `command` names the subcommand in that error.
project_arg :: proc(command: string) -> string {
	rest := os.args[2:]
	if len(rest) > 1 {
		fmt.eprintfln("error: %s takes at most one project argument", command)
		fmt.eprint(USAGE)
		os.exit(2)
	}
	if len(rest) == 1 {
		return rest[0]
	}
	return "sleipnir.json"
}
