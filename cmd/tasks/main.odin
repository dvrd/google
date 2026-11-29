// The project's task runner. Taskfile.yml builds it to build/tasks and every task
// is one of its commands, run from the repository root.
//
// ODIN selects the compiler (default "odin"). WEBTOOLS_SHARED selects the shared
// collection the dependencies come from (default ~/dev/oss/Odin/shared).
// GOOGLE_TASK_TIMEOUT_SCALE multiplies every deadline.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"

Command :: struct {
	name:        string,
	run:         proc(arguments: []string) -> int,
	usage:       string,
	description: string,
}

COMMANDS := [?]Command {
	{"check", check_command, "check", "Type-check every package, run the Odin suites, the vendored consumer and the controller's command line."},
	{"build", build_command, "build [Odin flags]", "Type-check the library and every program with vet and warnings as errors."},
	{
		"test",
		test_command,
		"test [--shared DIR] [--tier unit|integration|e2e] [--package PATH] [--internal-only] [-- Odin flags]",
		"Stage the checkout and run its Odin suites.",
	},
	{"test:tasks", tasks_test_command, "test:tasks", "Run the task runner's own suite (cmd/tasks/tests)."},
	{"consumer", consumer_command, "consumer", "Build and run a consumer, and the offline suite, against a vendored copy of the library."},
	{"qualify", qualify_command, "qualify <plan|run|reconcile|cleanup|status> [options]", "Build the live qualification controller and run it."},
	{"qualify:probe", probe_command, "qualify:probe [--out FILE]", "Build the live qualification probe (build/probe by default)."},
	{"qualify:cli", qualify_cli_command, "qualify:cli", "Drive the built controller end to end with a fake probe."},
	{"version", version_command, "version", "Show the current version and the one a release of the pending commits produces."},
}

// Type-checked by build: the library, then each program. The probe imports
// shared:google; the others only core:.
PROGRAMS :: []string{PROBE_PACKAGE, CONTROLLER_PACKAGE, FAKE_PACKAGE, "cmd/tasks"}

main :: proc() {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		os.exit(70)
	}
	context.allocator = virtual.arena_allocator(&arena)
	if len(os.args) < 2 || os.args[1] == "--help" || os.args[1] == "-h" {
		fmt.println("usage: tasks <command> [options]")
		for command in COMMANDS {
			fmt.printf("  %-14s %s\n", command.name, command.description)
		}
		os.exit(0 if len(os.args) >= 2 else 64)
	}
	name := os.args[1]
	arguments := os.args[2:]
	for command in COMMANDS {
		if name != command.name {
			continue
		}
		if len(arguments) == 1 && (arguments[0] == "--help" || arguments[0] == "-h") {
			fmt.printf("usage: tasks %s\n\n%s\n", command.usage, command.description)
			return
		}
		os.exit(command.run(arguments))
	}
	fmt.eprintf("tasks: unknown command %q (see tasks --help)\n", name)
	os.exit(64)
}

// Everything, in the order a failure is cheapest to find.
CHECK_STEPS :: []string{"build", "test:tasks", "test", "consumer", "qualify:cli"}

check_command :: proc(arguments: []string) -> int {
	if len(arguments) > 0 {
		return fail("check takes no options")
	}
	for step in CHECK_STEPS {
		command, found := command_find(step)
		if !found {
			return fail("check has no step %s", step)
		}
		if code := command.run(nil); code != 0 {
			fmt.eprintf("tasks: %s failed\n", step)
			return code
		}
	}
	return 0
}

command_find :: proc(name: string) -> (Command, bool) {
	for command in COMMANDS {
		if command.name == name {
			return command, true
		}
	}
	return {}, false
}

build_command :: proc(arguments: []string) -> int {
	work, created := work_directory("build")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)
	root := root_directory()
	shared, _, staged := stage_collection(work, fmt.aprintf("%s/src", root), fmt.aprintf("%s/tests", root), shared_source())
	if !staged {
		return fail("cannot stage the shared collection")
	}
	collection := fmt.aprintf("-collection:shared=%s", shared)
	library := make([dynamic]string)
	append(&library, compiler(), "check", "src", "-no-entry-point", "-vet", VET_PACKAGES, "-warnings-as-errors", collection)
	append(&library, ..arguments)
	if code := run(library[:], timeout = task_timeout(BUILD_TIMEOUT)); code != 0 {
		return code
	}
	for program in PROGRAMS {
		command := make([dynamic]string)
		append(&command, compiler(), "check", program, "-vet", VET_PACKAGES, "-warnings-as-errors", collection)
		append(&command, ..arguments)
		if code := run(command[:], timeout = task_timeout(BUILD_TIMEOUT)); code != 0 {
			return code
		}
	}
	return 0
}

// The task runner's suite: version parsing and the release bump rules.
tasks_test_command :: proc(arguments: []string) -> int {
	if len(arguments) > 0 {
		return fail("test:tasks takes no options")
	}
	work, created := work_directory("tasks-tests")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)
	command := []string {
		compiler(),
		"test",
		"cmd/tasks/tests",
		"-vet",
		"-warnings-as-errors",
		"-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
		fmt.aprintf("-out:%s/tests", work),
	}
	return run(command, timeout = task_timeout(SUITE_TIMEOUT))
}
