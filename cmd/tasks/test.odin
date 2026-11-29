package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// Suites whose cases must not overlap: the controller forks real children while
// other cases hold flock guards on their state directories.
SERIAL_SUITES :: []string{"tests/e2e/live_qualification/controller/tests"}

// Every suite is built with these unless the caller's flags already set them.
SUITE_FLAGS :: []string{"-vet", VET_PACKAGES, "-warnings-as-errors", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"}

// Every suite lives under one of these directories of tests/:
//   unit         one <name>_test.odin for each src/<name>.odin, no HTTP peer
//   integration  <name>[_<feature>]_test.odin driving a Client through a fake
//                peer, named after the src/<name>.odin the flow enters by
//   e2e          programs and real processes: the live qualification harness
TIERS :: []string{"unit", "integration", "e2e"}

// A directory under tests/<tier>/ holding *_test.odin files. It tests through
// shared:google; a private suite, tests/unit/internal or
// tests/unit/<package>/internal, is compiled inside src/ or src/<package>/ so it
// sees private names.
Suite :: struct {
	relative: string, // tests/unit, tests/e2e/live_qualification, ...
	tier:     string, // unit, integration, e2e
	name:     string, // unit, e2e/live_qualification, ... (what --package selects)
	owner:    string, // the package a private suite is compiled in: ".", drive, ...
	private:  bool,
}

// Runs every suite against a staged copy of the checkout, with the dependencies
// taken from the shared collection.
test_command :: proc(arguments: []string) -> int {
	selected := "all"
	tier := "all"
	internal_only := false
	dependencies := shared_source()
	user := make([dynamic]string)
	index := 0
	options: for index < len(arguments) {
		switch arguments[index] {
		case "--shared":
			value, ok := option_value(arguments, &index)
			if !ok || value == "" {
				return fail("--shared needs a directory")
			}
			dependencies = value
		case "--package":
			value, ok := option_value(arguments, &index)
			if !ok || value == "" {
				return fail("--package needs a suite under tests/, such as unit or e2e/live_qualification")
			}
			selected = strings.trim_suffix(strings.trim_prefix(value, "tests/"), "/")
		case "--tier":
			value, ok := option_value(arguments, &index)
			if !ok || !slice.contains(TIERS, value) {
				return fail("--tier needs one of unit, integration or e2e")
			}
			tier = value
		case "--internal-only":
			internal_only = true
		case "--":
			index += 1
			break options
		case:
			break options
		}
		index += 1
	}
	for flag in arguments[min(index, len(arguments)):] {
		if strings.has_prefix(flag, "-collection:shared=") {
			dependencies = flag[len("-collection:shared="):]
			continue
		}
		append(&user, flag)
	}
	root := root_directory()
	if !os.is_directory(fmt.aprintf("%s/src", root)) {
		return fail("no src/ in %s", root)
	}
	work, created := work_directory("tests")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)

	// The repository keeps its geometry (src/ beside tests/), so paths relative to
	// a test resolve as they do in the checkout.
	repository := fmt.aprintf("%s/repository", work)
	if !repository_stage(root, repository) {
		return fail("cannot stage the checkout")
	}
	if misplaced := layout_problems(repository); len(misplaced) > 0 {
		fmt.eprintln("Tests are out of layout (see TIERS in cmd/tasks/test.odin):")
		for problem in misplaced {
			fmt.eprintln(problem)
		}
		return 2
	}
	suites := suites_find(repository, selected, tier, internal_only)
	if len(suites) == 0 {
		return fail("no matching test suites")
	}
	targets := make([]string, len(suites))
	for suite, number in suites {
		target, ok := suite_target(repository, suite)
		if !ok {
			return 2
		}
		targets[number] = target
	}
	if escapes := imports_escaping(repository); len(escapes) > 0 {
		fmt.eprintln("Relative imports leave the repository; use shared:<library> instead:")
		for escape in escapes {
			fmt.eprintln(escape)
		}
		return 2
	}
	shared, names, staged := stage_collection(
		work,
		fmt.aprintf("%s/src", repository),
		fmt.aprintf("%s/tests", repository),
		dependencies,
	)
	if !staged {
		return fail("cannot stage the shared collection")
	}
	fmt.printf("Library %s from %s/src; dependencies from %s: %s\n", LIBRARY, root, dependencies, strings.join(names, " "))

	for suite, number in suites {
		copied, ok := private_copy(repository, suite, targets[number])
		if !ok {
			return 2
		}
		fmt.printf("Testing %s\n", suite.relative)
		command := make([dynamic]string)
		append(&command, compiler_path(), "test", targets[number])
		append(&command, ..suite_flags(suite, user[:], shared, fmt.aprintf("%s/tests", work)))
		code := run(command[:], repository, task_timeout(SUITE_TIMEOUT))
		for path in copied {
			os.remove(path)
		}
		if code != 0 {
			return code
		}
	}
	return 0
}

// The defaults the caller did not override, the caller's flags, the staged
// collection and, unless the caller gave one, an output path.
suite_flags :: proc(suite: Suite, user: []string, shared, output: string) -> []string {
	flags := make([dynamic]string)
	defaults := make([dynamic]string)
	append(&defaults, ..SUITE_FLAGS)
	if slice.contains(SERIAL_SUITES, suite.relative) {
		append(&defaults, "-define:ODIN_TEST_THREADS=1")
	}
	for flag in defaults {
		if !flag_given(user, flag) {
			append(&flags, flag)
		}
	}
	has_output := false
	for flag in user {
		has_output ||= strings.has_prefix(flag, "-out:")
		append(&flags, flag)
	}
	append(&flags, fmt.aprintf("-collection:shared=%s", shared))
	if !has_output {
		append(&flags, fmt.aprintf("-out:%s", output))
	}
	return flags[:]
}

// Whether the caller set the same flag, or the same -define: name or -vet*
// family, so a default never repeats or contradicts it.
flag_given :: proc(user: []string, flag: string) -> bool {
	key := flag
	if strings.has_prefix(flag, "-define:") {
		if equals := strings.index_byte(flag, '='); equals >= 0 {
			key = flag[:equals + 1]
		}
	} else if strings.has_prefix(flag, "-vet") {
		key = "-vet"
	}
	for given in user {
		if strings.has_prefix(given, key) {
			return true
		}
	}
	return false
}

suites_find :: proc(repository, selected, tier: string, internal_only: bool) -> []Suite {
	directories := make(map[string]bool)
	walker := os.walker_create(fmt.aprintf("%s/tests", repository))
	defer os.walker_destroy(&walker)
	for info in os.walker_walk(&walker) {
		if info.type == .Directory && strings.has_prefix(info.name, ".") {
			os.walker_skip_dir(&walker)
			continue
		}
		if info.type == .Regular && strings.has_suffix(info.name, "_test.odin") {
			directories[strings.clone(filepath.dir(info.fullpath))] = true
		}
	}
	suites := make([dynamic]Suite)
	for directory in directories {
		relative := strings.trim_prefix(directory, fmt.aprintf("%s/", repository))
		suite := suite_classify(relative)
		if selected != "all" && suite.name != selected {
			continue
		}
		if tier != "all" && suite.tier != tier {
			continue
		}
		if internal_only && !suite.private {
			continue
		}
		append(&suites, suite)
	}
	slice.sort_by(suites[:], proc(a, b: Suite) -> bool {return a.relative < b.relative})
	return suites[:]
}

// tests/<tier>[/<path>]. A suite outside a tier has an empty tier, which
// layout_problems reports.
suite_classify :: proc(relative: string) -> Suite {
	name := strings.trim_prefix(relative, "tests/")
	suite := Suite{relative = relative, name = name}
	for tier in TIERS {
		if name == tier || strings.has_prefix(name, fmt.aprintf("%s/", tier)) {
			suite.tier = tier
		}
	}
	if name == fmt.aprintf("%s/internal", suite.tier) {
		suite.owner, suite.private = ".", true
	} else if suite.tier != "" && strings.has_suffix(name, "/internal") {
		suite.owner = strings.trim_suffix(strings.trim_prefix(name, fmt.aprintf("%s/", suite.tier)), "/internal")
		suite.private = true
	}
	return suite
}

// Each problem with the layout TIERS describes: a suite outside a tier, a unit
// suite file without its src/ file or the reverse, an integration suite file not
// named after a src/ file.
layout_problems :: proc(repository: string) -> []string {
	problems := make([dynamic]string)
	sources := make(map[string]bool)
	entries, _ := os.read_all_directory_by_path(fmt.aprintf("%s/src", repository), context.allocator)
	for entry in entries {
		if entry.type == .Regular && strings.has_suffix(entry.name, ".odin") && !strings.has_suffix(entry.name, "_test.odin") {
			sources[strings.trim_suffix(entry.name, ".odin")] = true
		}
	}
	for suite in suites_find(repository, "all", "all", false) {
		if suite.tier == "" {
			append(&problems, fmt.aprintf("%s: not under tests/unit, tests/integration or tests/e2e", suite.relative))
		}
	}
	unit := make(map[string]bool)
	for tier in ([]string{"unit", "integration"}) {
		files, _ := os.read_all_directory_by_path(fmt.aprintf("%s/tests/%s", repository, tier), context.allocator)
		for file in files {
			if file.type != .Regular || !strings.has_suffix(file.name, "_test.odin") {
				continue
			}
			stem := strings.trim_suffix(file.name, "_test.odin")
			if tier == "unit" {
				unit[stem] = true
				if !sources[stem] {
					append(&problems, fmt.aprintf("tests/unit/%s: no src/%s.odin", file.name, stem))
				}
				continue
			}
			named := false
			for source in sources {
				named ||= stem == source || strings.has_prefix(stem, fmt.aprintf("%s_", source))
			}
			if !named {
				append(&problems, fmt.aprintf("tests/integration/%s: not named <src file>[_<feature>]_test.odin", file.name))
			}
		}
	}
	for source in sources {
		if !unit[source] {
			append(&problems, fmt.aprintf("src/%s.odin: no tests/unit/%s_test.odin", source, source))
		}
	}
	slice.sort(problems[:])
	return problems[:]
}

// The directory a suite is compiled in: its own, or for a private suite the
// package it tests, src/<package>, or <package> for a program outside src/.
suite_target :: proc(repository: string, suite: Suite) -> (target: string, ok: bool) {
	if !suite.private {
		return fmt.aprintf("%s/%s", repository, suite.relative), true
	}
	if suite.tier != "unit" {
		fail("private tests %s belong under tests/unit", suite.relative)
		return "", false
	}
	if suite.owner == "." {
		return fmt.aprintf("%s/src", repository), true
	}
	target = fmt.aprintf("%s/src/%s", repository, suite.owner)
	if !os.is_directory(target) && os.is_directory(fmt.aprintf("%s/%s", repository, suite.owner)) {
		target = fmt.aprintf("%s/%s", repository, suite.owner)
	}
	if !os.is_directory(target) {
		fail("private tests %s have no package src/%s", suite.relative, suite.owner)
		return "", false
	}
	return target, true
}

// Copies a private suite's files into its package for the time the suite runs,
// so a suite that imports shared:google/<package> never compiles another suite's
// tests. A file of the package is never replaced.
private_copy :: proc(repository: string, suite: Suite, target: string) -> (copied: []string, ok: bool) {
	paths := make([dynamic]string)
	if !suite.private {
		return paths[:], true
	}
	source := fmt.aprintf("%s/%s", repository, suite.relative)
	entries, _ := os.read_all_directory_by_path(source, context.allocator)
	for entry in entries {
		if entry.type != .Regular || !strings.has_suffix(entry.name, ".odin") {
			continue
		}
		destination := fmt.aprintf("%s/%s", target, entry.name)
		if os.exists(destination) {
			fail("private test %s/%s would replace %s", suite.relative, entry.name, strings.trim_prefix(destination, fmt.aprintf("%s/", repository)))
			for path in paths {
				os.remove(path)
			}
			return nil, false
		}
		if os.copy_file(destination, entry.fullpath) != nil {
			fail("cannot copy %s/%s", suite.relative, entry.name)
			return nil, false
		}
		append(&paths, destination)
	}
	return paths[:], true
}

// Tracked and untracked unignored files of the Git checkout.
repository_stage :: proc(root, repository: string) -> bool {
	listing, code := output({"git", "-C", root, "ls-files", "--cached", "--others", "--exclude-standard", "-z"})
	if code != 0 {
		return false
	}
	for relative in strings.split(listing, "\x00") {
		source := fmt.aprintf("%s/%s", root, relative)
		if relative == "" || !os.is_file(source) {
			continue
		}
		destination := fmt.aprintf("%s/%s", repository, relative)
		if !directory_ensure(filepath.dir(destination)) {
			return false
		}
		if error := os.copy_file(destination, source); error != nil {
			fmt.eprintf("tasks: %s: %v\n", relative, error)
			return false
		}
	}
	return true
}

// "file: import" for each relative import that leaves its tree: src/ for the
// library, the repository for the tests and programs. Other libraries are
// reached through shared:<name>.
imports_escaping :: proc(repository: string) -> []string {
	escapes := make([dynamic]string)
	for tree in ([]struct {
			scan, limit: string,
		}{{"src", "src"}, {"tests", ""}, {"cmd", ""}}) {
		limit := repository if tree.limit == "" else fmt.aprintf("%s/%s", repository, tree.limit)
		scan := fmt.aprintf("%s/%s", repository, tree.scan)
		if !os.is_directory(scan) {
			continue
		}
		walker := os.walker_create(scan)
		defer os.walker_destroy(&walker)
		for info in os.walker_walk(&walker) {
			if info.type != .Regular || !strings.has_suffix(info.name, ".odin") {
				continue
			}
			for line in strings.split_lines(read_text(info.fullpath)) {
				path, found := import_relative(line)
				if !found {
					continue
				}
				resolved, _ := filepath.clean(fmt.aprintf("%s/%s", filepath.dir(info.fullpath), path))
				if resolved != limit && !strings.has_prefix(resolved, fmt.aprintf("%s/", limit)) {
					append(&escapes, fmt.aprintf("%s: %s", strings.trim_prefix(info.fullpath, fmt.aprintf("%s/", repository)), path))
				}
			}
		}
	}
	return escapes[:]
}

// The path of `import [name] "./x"` or `"../x"`.
import_relative :: proc(line: string) -> (path: string, found: bool) {
	text := strings.trim_space(line)
	if !strings.has_prefix(text, "import ") {
		return "", false
	}
	open := strings.index_byte(text, '"')
	close := strings.last_index_byte(text, '"')
	if open < 0 || close <= open {
		return "", false
	}
	path = text[open + 1:close]
	return path, strings.has_prefix(path, "./") || strings.has_prefix(path, "../")
}
