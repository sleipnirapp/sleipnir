package main

import "core:fmt"
import "core:os"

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
//
// `project` is an optional path to a sleipnir.json file or to the directory
// containing one; it defaults to ./sleipnir.json. The `dev` subcommand shares
// this entry point and is added by a sibling ticket.

USAGE :: `sleipnir — build tool for Sleipnir applications

usage:
    sleipnir build [project]    build the standalone embedded executable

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
		rest := os.args[2:]
		if len(rest) > 1 {
			fmt.eprintln("error: build takes at most one project argument")
			fmt.eprint(USAGE)
			os.exit(2)
		}
		project := "sleipnir.json"
		if len(rest) == 1 {
			project = rest[0]
		}
		os.exit(run_build(project))
	case "-h", "--help", "help":
		fmt.print(USAGE)
		os.exit(0)
	case:
		fmt.eprintfln("error: unknown command %q", os.args[1])
		fmt.eprint(USAGE)
		os.exit(2)
	}
}
