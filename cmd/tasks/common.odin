package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

LIBRARY :: "google"

// Base deadlines. GOOGLE_TASK_TIMEOUT_SCALE, a positive integer, multiplies them.
BUILD_TIMEOUT :: 180 * time.Second
SUITE_TIMEOUT :: 300 * time.Second
TIMEOUT_SCALE_ENV :: "GOOGLE_TASK_TIMEOUT_SCALE"

// Vet only this repository's packages: the dependencies are vetted in their own
// repositories.
VET_PACKAGES :: "-vet-packages:google,unit,integration,support,main,qualification,qualification_test"

timeout_scale_parse :: proc(text: string, base: time.Duration) -> (scale: int, ok: bool) {
	if text == "" {
		return 1, true
	}
	value, parsed := strconv.parse_int(text, 10)
	if !parsed || value < 1 {
		return 0, false
	}
	if base > 0 && time.Duration(value) > max(time.Duration) / base {
		return 0, false
	}
	return value, true
}

// base multiplied by GOOGLE_TASK_TIMEOUT_SCALE. Stops the process when that is
// not a positive integer.
task_timeout :: proc(base: time.Duration) -> time.Duration {
	value, _ := os.lookup_env(TIMEOUT_SCALE_ENV, context.allocator)
	scale, ok := timeout_scale_parse(value, base)
	if !ok {
		fail("%s must be a positive integer", TIMEOUT_SCALE_ENV)
		os.exit(1)
	}
	return base * time.Duration(scale)
}

compiler :: proc() -> string {
	if value, found := os.lookup_env("ODIN", context.allocator); found && value != "" {
		return value
	}
	return "odin"
}

// The compiler as an absolute path, for children started in another directory.
compiler_path :: proc() -> string {
	name := compiler()
	if strings.contains_rune(name, '/') {
		absolute, _ := os.get_absolute_path(name, context.allocator)
		return absolute
	}
	search, _ := os.lookup_env("PATH", context.allocator)
	for directory in strings.split(search, ":") {
		candidate := fmt.aprintf("%s/%s", directory, name)
		if directory != "" && os.is_file(candidate) {
			return candidate
		}
	}
	return name
}

// The collection the dependencies come from: WEBTOOLS_SHARED, or
// ~/dev/oss/Odin/shared.
shared_source :: proc() -> string {
	if value, found := os.lookup_env("WEBTOOLS_SHARED", context.allocator); found && value != "" {
		return value
	}
	home, _ := os.lookup_env("HOME", context.allocator)
	return fmt.aprintf("%s/dev/oss/Odin/shared", home)
}

fail :: proc(format: string, arguments: ..any) -> int {
	fmt.eprintf("tasks: ")
	fmt.eprintf(format, ..arguments)
	fmt.eprintln()
	return 1
}

// A private scratch directory with a resolved path. Remove it with os.remove_all.
work_directory :: proc(name: string) -> (path: string, ok: bool) {
	created, error := os.make_directory_temp("", fmt.aprintf("google-%s-*", name), context.allocator)
	if error != nil {
		return "", false
	}
	resolved := posix.realpath(strings.clone_to_cstring(created))
	if resolved == nil {
		return "", false
	}
	return strings.clone(string(resolved)), true
}

root_directory :: proc() -> string {
	directory, _ := os.get_working_directory(context.allocator)
	return directory
}

Stage_Mode :: enum {
	// Link the library and each dependency into the collection.
	Link,
	// Copy them, as a consumer that vendors the library would.
	Copy,
}

// A collection in work/shared holding google from library (a src/ directory) and,
// from dependencies, every library it imports, directly or through another
// library or the compiler's own packages. tests, when set, is scanned for imports
// too.
stage_collection :: proc(
	work, library, tests, dependencies: string,
	mode: Stage_Mode = .Link,
) -> (
	shared: string,
	names: []string,
	ok: bool,
) {
	source, _ := os.get_absolute_path(dependencies, context.allocator)
	if !os.is_directory(source) {
		fail("no shared collection at %s", source)
		return "", nil, false
	}
	shared = fmt.aprintf("%s/shared", work)
	if os.make_directory(shared) != nil || !stage_one(library, fmt.aprintf("%s/%s", shared, LIBRARY), mode) {
		return "", nil, false
	}
	sdk, code := output({compiler(), "root"})
	if code != 0 {
		fail("cannot find the compiler's root")
		return "", nil, false
	}
	sdk = strings.trim_space(sdk)
	pending := make([dynamic]string)
	shared_imports(library, &pending, skip_tests = false)
	if tests != "" {
		shared_imports(tests, &pending, skip_tests = false)
	}
	shared_imports(fmt.aprintf("%s/core", sdk), &pending, skip_tests = true)
	shared_imports(fmt.aprintf("%s/vendor", sdk), &pending, skip_tests = true)
	seen := make(map[string]bool)
	seen[LIBRARY] = true
	staged := make([dynamic]string)
	for len(pending) > 0 {
		name := pop(&pending)
		if seen[name] {
			continue
		}
		seen[name] = true
		path := fmt.aprintf("%s/%s", source, name)
		if !os.is_directory(path) {
			fail("shared:%s is imported but not in %s", name, source)
			return "", nil, false
		}
		if !stage_one(path, fmt.aprintf("%s/%s", shared, name), mode) {
			return "", nil, false
		}
		append(&staged, name)
		shared_imports(path, &pending, skip_tests = false)
	}
	return shared, staged[:], true
}

stage_one :: proc(source, destination: string, mode: Stage_Mode) -> bool {
	switch mode {
	case .Link:
		return os.symlink(source, destination) == nil
	case .Copy:
		return tree_copy(source, destination)
	}
	return false
}

// Every file under source except hidden ones, followed through links.
tree_copy :: proc(source, destination: string) -> bool {
	resolved := posix.realpath(strings.clone_to_cstring(source))
	if resolved == nil || !directory_ensure(destination) {
		return false
	}
	root := strings.clone(string(resolved))
	walker := os.walker_create(root)
	defer os.walker_destroy(&walker)
	for info in os.walker_walk(&walker) {
		if strings.has_prefix(info.name, ".") {
			if info.type == .Directory {
				os.walker_skip_dir(&walker)
			}
			continue
		}
		relative := strings.trim_prefix(info.fullpath, fmt.aprintf("%s/", root))
		target := fmt.aprintf("%s/%s", destination, relative)
		switch info.type {
		case .Directory:
			if !directory_ensure(target) {
				return false
			}
		case .Regular:
			if !directory_ensure(filepath.dir(target)) || os.copy_file(target, info.fullpath) != nil {
				fail("cannot copy %s", info.fullpath)
				return false
			}
		case .Undetermined, .Symlink, .Named_Pipe, .Socket, .Block_Device, .Character_Device:
		}
	}
	return true
}

// Appends the library of every shared:<name> import in the .odin files under root.
shared_imports :: proc(root: string, names: ^[dynamic]string, skip_tests: bool) {
	if !os.is_directory(root) {
		return
	}
	walker := os.walker_create(root)
	defer os.walker_destroy(&walker)
	for info in os.walker_walk(&walker) {
		if info.type == .Directory && (strings.has_prefix(info.name, ".") || skip_tests && info.name == "tests") {
			os.walker_skip_dir(&walker)
			continue
		}
		if info.type != .Regular || !strings.has_suffix(info.name, ".odin") {
			continue
		}
		if skip_tests && strings.has_suffix(info.name, "_test.odin") {
			continue
		}
		text := read_text(info.fullpath)
		for at := strings.index(text, "\"shared:"); at >= 0; at = strings.index(text, "\"shared:") {
			text = text[at + len("\"shared:"):]
			end := 0
			for end < len(text) && identifier_byte(text[end]) {
				end += 1
			}
			if end > 0 {
				append(names, strings.clone(text[:end]))
			}
		}
	}
}

identifier_byte :: proc(c: u8) -> bool {
	return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}

// One child process in its own session, so a deadline ends everything it
// started. A descriptor left at -1 is /dev/null for stdin and inherited for
// stdout and stderr.
Spawn :: struct {
	command:     []string,
	directory:   string,
	environment: []string, // "NAME=value" added to this process's environment
	stdin:       posix.FD,
	stdout:      posix.FD,
	stderr:      posix.FD,
}

Child :: struct {
	pid:    posix.pid_t,
	reaped: bool,
	status: c.int, // valid when reaped
}

spawn :: proc(options: Spawn) -> (child: Child, ok: bool) {
	arguments := make([]cstring, len(options.command) + 1)
	for argument, index in options.command {
		arguments[index] = strings.clone_to_cstring(argument)
	}
	variables := make([]cstring, len(options.environment) + 1)
	for variable, index in options.environment {
		variables[index] = strings.clone_to_cstring(variable)
	}
	directory := strings.clone_to_cstring(options.directory)
	null := posix.open("/dev/null", {.RDWR})
	pid := posix.fork()
	if pid == 0 {
		// Only system calls from here.
		posix.setsid()
		if options.directory != "" && posix.chdir(directory) != .OK {
			posix._exit(126)
		}
		posix.dup2(options.stdin if options.stdin >= 0 else null, 0)
		if options.stdout >= 0 {
			posix.dup2(options.stdout, 1)
		}
		if options.stderr >= 0 {
			posix.dup2(options.stderr, 2)
		}
		for descriptor in 3 ..< 1024 {
			posix.close(posix.FD(descriptor))
		}
		for variable in variables[:len(options.environment)] {
			posix.putenv(variable)
		}
		posix.execvp(arguments[0], raw_data(arguments))
		posix._exit(127)
	}
	for _, index in options.command {
		delete(arguments[index])
	}
	for _, index in options.environment {
		delete(variables[index])
	}
	delete(directory)
	delete(arguments)
	delete(variables)
	posix.close(null)
	if pid < 0 {
		return {}, false
	}
	return {pid = pid}, true
}

// The exit code of child, or finished == false after it outlived timeout and was
// killed with its whole session. A zero timeout waits without limit.
wait :: proc(child: ^Child, timeout: time.Duration = 0) -> (code: int, finished: bool) {
	started := time.tick_now()
	for !child.reaped {
		result := posix.waitpid(child.pid, &child.status, {.NOHANG} if timeout > 0 else {})
		if result == child.pid {
			child.reaped = true
			break
		}
		if result < 0 && posix.errno() != .EINTR {
			return -1, true
		}
		if timeout > 0 && time.tick_since(started) >= timeout {
			stop(child)
			return -1, false
		}
		time.sleep(5 * time.Millisecond)
	}
	return exit_code(child.status), true
}

exit_code :: proc(status: c.int) -> int {
	if posix.WIFEXITED(status) {
		return int(posix.WEXITSTATUS(status))
	}
	return 128 + int(posix.WTERMSIG(status))
}

// Ends the child and the session it started, and reaps it. The child is signalled
// first because it may not have called setsid yet.
stop :: proc(child: ^Child) {
	if child.reaped {
		return
	}
	posix.kill(child.pid, .SIGTERM)
	posix.killpg(child.pid, .SIGTERM)
	time.sleep(50 * time.Millisecond)
	posix.kill(child.pid, .SIGKILL)
	posix.killpg(child.pid, .SIGKILL)
	for {
		result := posix.waitpid(child.pid, &child.status, {})
		if result < 0 && posix.errno() == .EINTR {
			continue
		}
		child.reaped = result == child.pid
		break
	}
}

// Runs a command with this process's output and returns its exit code; 124 means
// it outlived timeout.
run :: proc(command: []string, directory := "", timeout: time.Duration = 0, environment: []string = nil) -> int {
	child, started := spawn({command = command, directory = directory, environment = environment, stdin = -1, stdout = -1, stderr = -1})
	if !started {
		return fail("cannot start %s", command[0])
	}
	code, finished := wait(&child, timeout)
	if !finished {
		fmt.eprintf("tasks: %s did not finish in %v\n", command[0], timeout)
		return 124
	}
	return code
}

// The standard output of a command, bounded by the task deadline by default.
output :: proc(command: []string, directory := "", timeout: time.Duration = 0) -> (text: string, code: int) {
	deadline := task_timeout(BUILD_TIMEOUT) if timeout == 0 else timeout
	started := time.tick_now()
	pipes: [2]posix.FD
	if posix.pipe(&pipes) != .OK {
		return "", 127
	}
	child, ok := spawn({command = command, directory = directory, stdin = -1, stdout = pipes[1], stderr = -1})
	posix.close(pipes[1])
	if !ok {
		posix.close(pipes[0])
		return "", 127
	}
	flags := posix.fcntl(pipes[0], .GETFL)
	if flags < 0 || posix.fcntl(pipes[0], .SETFL, flags | transmute(c.int)posix.O_Flags{.NONBLOCK}) < 0 {
		posix.close(pipes[0])
		stop(&child)
		return "", 127
	}

	buffer := make([dynamic]u8)
	for {
		chunk: [4096]u8
		count := posix.read(pipes[0], raw_data(&chunk), len(chunk))
		if count > 0 {
			append(&buffer, ..chunk[:int(count)])
		} else if count < 0 && posix.errno() != .EAGAIN && posix.errno() != .EWOULDBLOCK && posix.errno() != .EINTR {
			posix.close(pipes[0])
			stop(&child)
			delete(buffer)
			return "", 127
		}

		result := posix.waitpid(child.pid, &child.status, {.NOHANG})
		if result == child.pid {
			child.reaped = true
			// Drain bytes written before the child exited.
			for {
				count = posix.read(pipes[0], raw_data(&chunk), len(chunk))
				if count > 0 {
					append(&buffer, ..chunk[:int(count)])
				} else {
					break
				}
			}
			posix.close(pipes[0])
			return string(buffer[:]), exit_code(child.status)
		}
		if result < 0 && posix.errno() != .EINTR {
			posix.close(pipes[0])
			stop(&child)
			delete(buffer)
			return "", 127
		}
		if time.tick_since(started) >= deadline {
			posix.close(pipes[0])
			stop(&child)
			delete(buffer)
			return "", 124
		}
		time.sleep(5 * time.Millisecond)
	}
}

read_text :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.allocator)
	return string(data)
}

// Creates a directory and its parents; an existing directory is fine.
directory_ensure :: proc(path: string) -> bool {
	os.make_directory_all(path)
	return os.is_directory(path)
}

// Writes text to path, creating its directory.
write_text :: proc(path, text: string, executable := false) -> bool {
	directory_ensure(filepath.dir(path)) or_return
	if os.write_entire_file(path, transmute([]u8)text) != nil {
		return false
	}
	mode: posix.mode_t = {.IRUSR, .IWUSR}
	if executable {
		mode += {.IXUSR}
	}
	return posix.chmod(strings.clone_to_cstring(path), mode) == .OK
}

option_value :: proc(arguments: []string, index: ^int) -> (value: string, ok: bool) {
	if index^ + 1 >= len(arguments) {
		return "", false
	}
	index^ += 1
	return arguments[index^], true
}
