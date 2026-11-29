package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:time"

CONTROLLER_PACKAGE :: "tests/e2e/live_qualification/controller/cmd"
FAKE_PACKAGE :: "tests/e2e/live_qualification/controller/fake"
PROBE_PACKAGE :: "tests/e2e/live_qualification"
CONTROLLER_OUTPUT :: "build/qualify"
PROBE_OUTPUT :: "build/probe"

// Builds the qualification controller and runs it with the caller's arguments:
// plan, run, reconcile, cleanup or status. Only run, reconcile and cleanup with
// --live reach Google, through the probe that plan recorded.
qualify_command :: proc(arguments: []string) -> int {
	if code := controller_build(CONTROLLER_OUTPUT); code != 0 {
		return code
	}
	command := make([dynamic]string)
	append(&command, CONTROLLER_OUTPUT)
	append(&command, ..arguments)
	return run(command[:])
}

// Builds the live probe that plan records, against the staged shared collection.
probe_command :: proc(arguments: []string) -> int {
	output := PROBE_OUTPUT
	for index := 0; index < len(arguments); index += 1 {
		switch arguments[index] {
		case "--out":
			output = option_value(arguments, &index) or_else ""
			if output == "" {
				return fail("--out needs a file")
			}
		case:
			return fail("unknown option: %s", arguments[index])
		}
	}
	work, created := work_directory("probe")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)
	root := root_directory()
	shared, _, staged := stage_collection(work, fmt.aprintf("%s/src", root), fmt.aprintf("%s/%s", root, PROBE_PACKAGE), shared_source())
	if !staged {
		return fail("cannot stage the shared collection")
	}
	if !directory_ensure("build") {
		return fail("cannot create build/")
	}
	code := run(
		{compiler(), "build", PROBE_PACKAGE, "-vet", VET_PACKAGES, "-warnings-as-errors", fmt.aprintf("-collection:shared=%s", shared), fmt.aprintf("-out:%s", output)},
		timeout = task_timeout(BUILD_TIMEOUT),
	)
	if code == 0 {
		fmt.printf("Probe built at %s\n", output)
	}
	return code
}

controller_build :: proc(output: string) -> int {
	if !directory_ensure("build") {
		return fail("cannot create build/")
	}
	return run(
		{compiler(), "build", CONTROLLER_PACKAGE, "-vet", VET_PACKAGES, "-warnings-as-errors", fmt.aprintf("-out:%s", output)},
		timeout = task_timeout(BUILD_TIMEOUT),
	)
}

// Drives the built controller end to end with a fake probe: plan, a live run to
// COMPLETE, status equal to the run's receipt, and an interrupted run whose stalled
// probe is ended with it.
qualify_cli_command :: proc(arguments: []string) -> int {
	if len(arguments) > 0 {
		return fail("qualify:cli takes no options")
	}
	work, created := work_directory("qualify-cli")
	if !created {
		return fail("cannot create a work directory")
	}
	defer os.remove_all(work)
	if !qualify_cli(work) {
		return 1
	}
	fmt.println("Google CLI plan/run/status and interrupted-child cleanup: PASS")
	return 0
}

qualify_cli :: proc(work: string) -> bool {
	controller := fmt.aprintf("%s/controller", work)
	probe := fmt.aprintf("%s/probe", work)
	stall := fmt.aprintf("%s/stall", work)
	expect(controller_build(controller) == 0, "the controller builds") or_return
	fake := []string{compiler(), "build", FAKE_PACKAGE, "-vet", "-warnings-as-errors", fmt.aprintf("-out:%s", probe)}
	expect(run(fake, timeout = task_timeout(BUILD_TIMEOUT)) == 0, "the fake probe builds") or_return
	copied := os.copy_file(stall, probe) == nil && posix.chmod(fmt.ctprintf("%s", stall), {.IRUSR, .IWUSR, .IXUSR}) == .OK
	expect(copied, "the fake probe is copied as stall") or_return
	credential := fmt.aprintf("%s/credential", work)
	scope := fmt.aprintf("%s/scope.json", work)
	scope_text := fmt.aprintf(
		`{{"schema":1,"credential_file":%q,"spreadsheet_id":"fixture_spreadsheet","drive_folder_id":"fixture_folder","allow_write":true}}`,
		credential,
	)
	expect(write_text(credential, "fake-private-material") && write_text(scope, scope_text), "the scope is written") or_return

	state := fmt.aprintf("%s/state", work)
	plan := controller_json({controller, "plan", "--scope", scope, "--binary", probe, "--state-dir", state}) or_return
	expect(text_field(plan, "phase") == "PREPARED" && !bool_field(plan, "qualified"), "plan is PREPARED and not qualified") or_return
	complete := controller_json({controller, "run", "--scope", scope, "--state-dir", state, "--live"}) or_return
	expect(
		text_field(complete, "phase") == "COMPLETE" &&
		bool_field(complete, "qualified") &&
		text_field(field(complete, "write_result"), "cells") == "Owned" &&
		text_field(field(complete, "cleanup_result"), "cells") == "Empty",
		"a live run is COMPLETE, owns the written cells and leaves them empty",
	) or_return
	status := controller_json({controller, "status", "--state-dir", state}) or_return
	expect(json_equal(complete, status), "status repeats the run's receipt") or_return

	stalled := fmt.aprintf("%s/stalled", work)
	controller_json({controller, "plan", "--scope", scope, "--binary", stall, "--state-dir", stalled}) or_return
	return interrupted_run(controller, scope, stalled)
}

// Starts a live run on the stalling probe, interrupts the controller once the
// probe is up, and checks the receipt and that the probe did not survive it.
interrupted_run :: proc(controller, scope, state: string) -> bool {
	receipt := fmt.aprintf("%s.receipt", state)
	file := posix.open(fmt.ctprintf("%s", receipt), {.WRONLY, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
	expect(file >= 0, "the receipt file is created") or_return
	child, started := spawn({command = {controller, "run", "--scope", scope, "--state-dir", state, "--live"}, stdin = -1, stdout = file, stderr = -1})
	posix.close(file)
	expect(started, "the controller starts") or_return
	defer stop(&child)
	pid_file := fmt.aprintf("%s.pid", scope)
	for _ in 0 ..< 200 {
		if os.is_file(pid_file) {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	expect(os.is_file(pid_file), "the stalling probe starts") or_return
	time.sleep(20 * time.Millisecond)
	peer := posix.pid_t(parse_pid(read_text(pid_file)))
	posix.kill(child.pid, .SIGTERM)
	code, finished := wait(&child, task_timeout(30 * time.Second))
	expect(finished, "the interrupted controller exits") or_return
	expect(code == 2, "the interrupted controller exits 2") or_return
	value, parsed := json_parse(read_text(receipt))
	expect(
		parsed &&
		text_field(value, "phase") == "READ_INTENT" &&
		text_field(value, "reason") == "NATIVE_OUTCOME_UNKNOWN" &&
		!bool_field(value, "qualified"),
		"an interrupted run stops at READ_INTENT with an unknown outcome",
	) or_return
	return expect(peer > 0 && posix.kill(peer, posix.Signal(0)) != .OK, "the stalled probe does not survive the controller")
}

parse_pid :: proc(text: string) -> int {
	value := 0
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {
			break
		}
		value = value * 10 + int(c - '0')
	}
	return value
}

// The controller's JSON output after a successful exit.
controller_json :: proc(command: []string) -> (value: json.Value, ok: bool) {
	text, exit := output(command)
	if exit != 0 {
		fail("%s %s exited %d: %s", command[0], command[1], exit, text)
		return nil, false
	}
	value, ok = json_parse(text)
	if !ok {
		fail("%s %s printed no JSON: %s", command[0], command[1], text)
	}
	return
}

expect :: proc(condition: bool, what: string) -> bool {
	if !condition {
		fail("expected: %s", what)
	}
	return condition
}

json_parse :: proc(text: string) -> (json.Value, bool) {
	value, error := json.parse_string(text)
	return value, error == .None
}

field :: proc(value: json.Value, key: string) -> json.Value {
	object, ok := value.(json.Object)
	if !ok {
		return nil
	}
	return object[key]
}

text_field :: proc(value: json.Value, key: string) -> string {
	text, _ := field(value, key).(json.String)
	return text
}

bool_field :: proc(value: json.Value, key: string) -> bool {
	flag, _ := field(value, key).(json.Boolean)
	return flag
}

json_equal :: proc(a, b: json.Value) -> bool {
	switch x in a {
	case json.Null:
		_, ok := b.(json.Null)
		return ok
	case json.Integer:
		y, ok := b.(json.Integer)
		return ok && x == y
	case json.Float:
		y, ok := b.(json.Float)
		return ok && x == y
	case json.Boolean:
		y, ok := b.(json.Boolean)
		return ok && x == y
	case json.String:
		y, ok := b.(json.String)
		return ok && x == y
	case json.Array:
		y, ok := b.(json.Array)
		if !ok || len(x) != len(y) {
			return false
		}
		for item, index in x {
			if !json_equal(item, y[index]) {
				return false
			}
		}
		return true
	case json.Object:
		y, ok := b.(json.Object)
		if !ok || len(x) != len(y) {
			return false
		}
		for key, item in x {
			other, found := y[key]
			if !found || !json_equal(item, other) {
				return false
			}
		}
		return true
	}
	return b == nil
}
