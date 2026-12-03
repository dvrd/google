#+feature dynamic-literals
package qualification

import "base:intrinsics"
import "core:c"
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/hex"
import j "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import p "core:sys/posix"
import "core:time"

Error :: union {
	string,
}
Value :: j.Value
Object :: j.Object
Args :: struct {
	command, scope, binary, state_dir: string,
	live:                              bool,
}
Launcher :: #type proc(args: Args, state: Value, action: string, deadline: time.Tick) -> (Value, Error)
MAX_JSON :: 16384
interrupted: u32
interrupt :: proc "c" (_: p.Signal) {
	intrinsics.atomic_store(&interrupted, 1)
}
when ODIN_OS == .Darwin {
	foreign import libc "system:System"
} else {
	foreign import libc "system:c"
}
foreign libc {
	@(link_name = "flock")
	lock_fd :: proc "c" (fd: p.FD, operation: c.int) -> c.int ---
	@(link_name = "_exit")
	child_exit :: proc "c" (code: c.int) -> ! ---
}
S :: proc(value: string) -> Value {
	return j.String(value)
}
I :: proc(value: i64) -> Value {
	return j.Integer(value)
}
B :: proc(value: bool) -> Value {
	return j.Boolean(value)
}
O :: proc() -> Value {
	return make(Object, 32)
}
get :: proc(value: Value, key: string) -> Value {
	if object, ok := value.(Object); ok {
		if v, present := object[key]; present {
			return v
		}
	}; return j.Null(nil)
}
text :: proc(value: Value) -> string {
	s, _ := value.(j.String)

	return string(s)
}
integer :: proc(value: Value) -> (i64, bool) {
	i, ok := value.(j.Integer)

	return i64(i), ok
}
boolean :: proc(value: Value) -> bool {
	b, _ := value.(j.Boolean)

	return bool(b)
}
put :: proc(value: ^Value, key: string, item: Value) {
	object := value^.(Object)
	object[key] = item
	value^ = object
}
remove :: proc(value: ^Value, key: string) {
	object := value^.(Object)
	delete_key(&object, key)
	value^ = object
}
path_join :: proc(directory, name: string) -> string {
	return fmt.aprintf("%s/%s", directory, name)
}
hash :: proc(data: []u8) -> string {
	state: sha2.Context_256
	sha2.init_256(&state)
	sha2.update(&state, data)
	digest: [32]u8
	sha2.final(&state, digest[:])
	encoded, _ := hex.encode(digest[:])

	return string(encoded)
}
credential_hash_fd :: proc(fd: p.FD) -> (digest: string, failure: Error) {
	info: p.stat_t
	if p.fstat(fd, &info) != {} || info.st_size <= 0 || info.st_size > 65536 {
		return "", "PRIVATE_FILE_REQUIRED"
	}

	data := make([]u8, int(info.st_size))
	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	used := 0
	for used < len(data) {
		n := p.read(fd, raw_data(data[used:]), c.size_t(int(len(data)) - used))
		if n <= 0 {
			return "", "PRIVATE_FILE_REQUIRED"
		}
		used += int(n)
	}

	return hash(data), nil
}

// All returned JSON is owned by the caller's arena; no provider output is logged.
parse :: proc(data: []u8) -> (Value, Error) {
	if len(data) > MAX_JSON || !j.is_valid(data, .JSON, true) {
		return {}, "INVALID_JSON"
	}

	tokenizer := j.make_tokenizer(string(data), .JSON, true)
	depth := 0
	complete := false
	previous: j.Token_Kind
	keys: [32]map[string]bool

	for {
		token, error := j.get_token(&tokenizer)

		if token.kind == .EOF && (error == .None || error == .EOF) {
			break
		}

		if error != .None || complete {
			return {}, "INVALID_JSON"
		}

		if previous == .Comma && (token.kind == .Close_Brace || token.kind == .Close_Bracket) {
			return {}, "INVALID_JSON"
		}

		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			if depth == 32 {
				return {}, "INVALID_JSON"
			}; keys[depth] = make(map[string]bool); depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .String:
			// Tokenizer keys retain their quoted spelling. Decode before comparing
			// so escaped aliases cannot bypass the duplicate-key guard.
			lookahead := tokenizer
			next, next_error := j.get_token(&lookahead)
			if next_error == .None && next.kind == .Colon {
				if depth <= 0 {
					return {}, "INVALID_JSON"
				}

				decoded, decode_error := j.parse(transmute([]u8)token.text, .JSON, true)

				if decode_error != nil {
					return {}, "INVALID_JSON"
				}

				key := text(decoded)

				if keys[depth - 1][key] {
					return {}, "DUPLICATE_JSON_KEY"
				}

				keys[depth - 1][key] = true
			}
		case .Infinity, .NaN:
			return {}, "INVALID_JSON"
		case .Integer:
			_, valid := strconv.parse_i64(token.text)
			if !valid {
				return {}, "INVALID_JSON"
			}
		case .Float:
			number, valid := strconv.parse_f64(token.text)
			if !valid || math.is_inf(number) || math.is_nan(number) {
				return {}, "INVALID_JSON"
			}
		}

		if depth < 0 {
			return {}, "INVALID_JSON"
		}; complete = depth == 0; previous = token.kind
	}

	value, error := j.parse(data, .JSON, true)

	if error != nil {
		return {}, "INVALID_JSON"
	}; return value, nil
}
private_fd :: proc(fd: p.FD) -> Error {
	info: p.stat_t
	if p.fstat(fd, &info) != {} ||
	   !p.S_ISREG(info.st_mode) ||
	   info.st_uid != p.geteuid() ||
	   u32(transmute(p._mode_t)info.st_mode) & 0o7777 != 0o600 ||
	   info.st_nlink != 1 {
		return "PRIVATE_FILE_REQUIRED"
	}

	return nil
}
read_private :: proc(path: string) -> (data: []u8, failure: Error) {
	name := strings.clone_to_cstring(path)
	defer delete(name)
	fd := p.open(name, {.NOFOLLOW, .NONBLOCK})

	if fd < 0 {
		return nil, "PRIVATE_FILE_REQUIRED"
	}; defer p.close(fd)
	private_fd(fd) or_return
	info: p.stat_t

	if p.fstat(fd, &info) != {} || info.st_size > MAX_JSON || info.st_size < 0 {
		return nil, "JSON_TOO_LARGE"
	}

	data = make([]u8, MAX_JSON + 1)
	used := 0

	for used < len(data) {
		n := p.read(fd, raw_data(data[used:]), c.size_t(int(len(data)) - used))

		if n < 0 {
			return nil, "PRIVATE_READ_FAILED"
		}; if n == 0 {
			break
		}; used += int(n)
	}

	if used > MAX_JSON {
		return nil, "JSON_TOO_LARGE"
	}; return data[:used], nil
}
valid_id :: proc(id: string) -> bool {
	if len(id) < 8 || len(id) > 200 || strings.contains(strings.to_lower(id), "replace") {
		return false
	}

	for byte in transmute([]u8)id {
		if !(byte >= 'a' && byte <= 'z' ||
			   byte >= 'A' && byte <= 'Z' ||
			   byte >= '0' && byte <= '9' ||
			   byte == '_' ||
			   byte == '-') {
			return false
		}
	}

	return true
}
manifest :: proc(path: string) -> (value: Value, digest: string, failure: Error) {
	if !os.is_absolute_path(path) {
		return {}, "", "ABSOLUTE_PATH_REQUIRED"
	}

	data := read_private(path) or_return
	value = parse(data) or_return
	object, ok := value.(Object)
	schema, schema_ok := integer(get(value, "schema"))
	_, write_ok := get(value, "allow_write").(j.Boolean)

	if !ok || len(object) != 5 || !schema_ok || schema != 1 || !write_ok {
		return {}, "", "SCOPE_SCHEMA_INVALID"
	}

	sheet, folder := text(get(value, "spreadsheet_id")), text(get(value, "drive_folder_id"))

	if !valid_id(sheet) || !valid_id(folder) || sheet == folder {
		return {}, "", "RESOURCE_ID_INVALID"
	}

	credential := text(get(value, "credential_file"))

	if !os.is_absolute_path(credential) || len(credential) > 4096 {
		return {}, "", "CREDENTIAL_PATH_INVALID"
	}

	for byte in transmute([]u8)credential {
		if byte < 32 {
			return {}, "", "CREDENTIAL_PATH_INVALID"
		}
	}

	for part in strings.split(credential, "/") {
		if part == ".." {
			return {}, "", "CREDENTIAL_PATH_INVALID"
		}
	}

	return value, hash(data), nil
}
binary_hash :: proc(path: string) -> (string, Error) {
	if !os.is_absolute_path(path) {
		return "", "ABSOLUTE_BINARY_REQUIRED"
	}

	name := strings.clone_to_cstring(path)
	defer delete(name)
	fd := p.open(name, {.NOFOLLOW, .NONBLOCK})

	if fd < 0 {
		return "", "EXECUTABLE_REQUIRED"
	}; defer p.close(fd)
	info: p.stat_t
	if p.fstat(fd, &info) != {} ||
	   !p.S_ISREG(info.st_mode) ||
	   info.st_size > 128 << 20 ||
	   u32(transmute(p._mode_t)info.st_mode) & 0o022 != 0 ||
	   p.access(name, {.X_OK}) != {} {
		return "", "EXECUTABLE_REQUIRED"
	}

	data := make([]u8, int(info.st_size))
	read := 0

	for read < len(data) {
		n := p.read(fd, raw_data(data[read:]), c.size_t(int(len(data)) - read))

		if n <= 0 {
			return "", "BINARY_READ_FAILED"
		}; read += int(n)
	}

	return hash(data), nil
}
atomic :: proc(directory, name: string, value: Value) -> Error {
	data, error := j.marshal(value)

	if error != nil || len(data) > MAX_JSON {
		return "STATE_TOO_LARGE"
	}

	temporary := strings.clone_to_cstring(path_join(directory, ".qualification-XXXXXX"))
	fd := p.mkstemp(temporary)

	if fd < 0 {
		return "STATE_WRITE_FAILED"
	}

	defer {
		p.close(fd)
		p.unlink(temporary)
	}

	if p.fchmod(fd, {.IRUSR, .IWUSR}) != {} {
		return "STATE_WRITE_FAILED"
	}

	written := p.write(fd, raw_data(data), c.size_t(len(data)))

	if written != int(len(data)) || p.fsync(fd) != {} {
		return "STATE_WRITE_FAILED"
	}

	destination := path_join(directory, name)
	to := strings.clone_to_cstring(destination)

	if p.rename(temporary, to) != {} {
		return "STATE_RENAME_FAILED"
	}

	owner := p.open(strings.clone_to_cstring(directory), {.DIRECTORY})

	if owner < 0 {
		return "STATE_SYNC_FAILED"
	}; defer p.close(owner)
	if p.fsync(owner) != {} {
		return "STATE_SYNC_FAILED"
	}; return nil
}
locked :: proc(directory: string) -> (p.FD, Error) {
	if !os.is_absolute_path(directory) {
		return -1, "ABSOLUTE_PATH_REQUIRED"
	}

	name := strings.clone_to_cstring(directory)

	if p.mkdir(name, {.IRUSR, .IWUSR, .IXUSR}) != {} && p.errno() != .EEXIST {
		return -1, "PRIVATE_DIRECTORY_REQUIRED"
	}

	info: p.stat_t
	if p.lstat(name, &info) != {} ||
	   !p.S_ISDIR(info.st_mode) ||
	   info.st_uid != p.geteuid() ||
	   u32(transmute(p._mode_t)info.st_mode) & 0o7777 != 0o700 {
		return -1, "PRIVATE_DIRECTORY_REQUIRED"
	}

	fd := p.open(
		strings.clone_to_cstring(path_join(directory, "owner.lock")),
		{.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC},
		p.mode_t{.IRUSR, .IWUSR},
	)

	if fd < 0 {
		return -1, "PRIVATE_FILE_REQUIRED"
	}

	if private_fd(fd) != nil || lock_fd(fd, 2 | 4) != 0 {
		p.close(fd)
		return -1, "RUN_ALREADY_LOCKED"
	}; return fd, nil
}
load_state :: proc(directory: string) -> (value: Value, failure: Error) {
	data := read_private(path_join(directory, "state.json")) or_return

	return parse(data)
}
receipt :: proc(directory: string, state: Value, reason: string = "") -> (value: Value, failure: Error) {
	result := O()
	for key in ([]string{"run_id", "scope_sha256", "binary_sha256", "phase"}) {put(&result, key, get(state, key))}
	phase := text(get(state, "phase"))
	put(&result, "schema", I(1))
	put(&result, "qualified", B(phase == "READ_ONLY_QUALIFIED" || phase == "COMPLETE"))
	put(&result, "account_data_logged", B(false))

	if reason != "" {
		put(&result, "reason", S(reason))
	}

	for key in ([]string{"last_result", "write_result", "cleanup_result"}) {
		if item := get(state, key); item != nil {
			if _, absent := item.(j.Null); !absent {
				put(&result, key, item)
			}
		}
	}

	atomic(directory, "receipt.json", result) or_return

	return result, nil
}
prepare :: proc(args: Args) -> (value: Value, failure: Error) {
	scope, digest := manifest(args.scope) or_return
	binary := binary_hash(args.binary) or_return
	owner := locked(args.state_dir) or_return
	defer p.close(owner)

	if _, e := os.stat(path_join(args.state_dir, "state.json"), context.allocator); e == nil {
		return {}, "RUN_ALREADY_EXISTS"
	}

	random: [16]u8
	crypto.rand_bytes(random[:])
	encoded, _ := hex.encode(random[:])
	state := O()
	put(&state, "schema", I(1))
	put(&state, "run_id", S(string(encoded)))
	put(&state, "scope_sha256", S(digest))
	put(&state, "binary_sha256", S(binary))
	put(&state, "binary", S(args.binary))
	put(&state, "phase", S("PREPARED"))
	put(&state, "allow_write", get(scope, "allow_write"))
	atomic(args.state_dir, "state.json", state) or_return

	return receipt(args.state_dir, state)
}

valid_run_id :: proc(id: string) -> bool {
	if len(id) != 32 {
		return false
	}; for byte in transmute([]u8)id {
		if !(byte >= '0' && byte <= '9' || byte >= 'a' && byte <= 'f') {
			return false
		}
	}; return true
}
allowed :: proc(value: string, choices: []string) -> bool {
	for choice in choices {
		if value == choice {
			return true
		}
	}; return false
}
validate_result :: proc(value: Value, code: int) -> Error {
	object, ok := value.(Object)

	if !ok || len(object) != 10 {
		return "NATIVE_RESULT_INVALID"
	}

	good, good_ok := get(value, "ok").(j.Boolean)

	if !good_ok || code != 0 && code != 2 || bool(good) != (code == 0) {
		return "NATIVE_RESULT_INVALID"
	}

	for key in ([]string{"schema", "provider_status", "requests", "token_exchanges"}) {
		if _, valid := integer(get(value, key)); !valid {
			return "NATIVE_RESULT_INVALID"
		}
	}

	schema, _ := integer(get(value, "schema"))
	status, _ := integer(get(value, "provider_status"))
	requests, _ := integer(get(value, "requests"))
	tokens, _ := integer(get(value, "token_exchanges"))

	if schema != 1 || status < 0 || status > 599 || requests < 0 || requests > 24 || tokens < 0 || tokens > 24 {
		return "NATIVE_RESULT_INVALID"
	}

	if !allowed(
		   text(get(value, "reason")),
		   {
			   "None",
			   "Invalid_Arguments",
			   "Invalid_Scope",
			   "Credential_Error",
			   "Request_Limit",
			   "Provider_Error",
			   "Resource_Mismatch",
			   "Foreign_Cell",
			   "Write_Disabled",
			   "Response_Mismatch",
			   "Trust_Root_Error",
		   },
	   ) ||
	   !allowed(text(get(value, "cells")), {"Unverified", "Empty", "Owned", "Foreign"}) ||
	   !allowed(text(get(value, "write_effect")), {"Unknown", "Not_Sent", "Response_Received"}) ||
	   !allowed(
			   text(get(value, "provider_kind")),
			   {
				   "None",
				   "Invalid_Config",
				   "Invalid_Credentials",
				   "Invalid_Private_Key",
				   "Invalid_Time",
				   "Invalid_Range",
				   "Invalid_Request",
				   "Invalid_Response",
				   "Allocation_Failed",
				   "Signing_Failed",
				   "Read_Failed",
				   "HTTP_Failed",
				   "Unauthorized",
				   "Forbidden",
				   "Rate_Limited",
				   "API_Failed",
				   "Limit_Exceeded",
			   },
		   ) ||
	   !allowed(
			   text(get(value, "trust_kind")),
			   {
				   "None",
				   "Invalid_State",
				   "Invalid_Roots",
				   "Limit_Exceeded",
				   "Allocation_Failed",
			   },
		   ) {
		return "NATIVE_RESULT_INVALID"
	}

	return nil
}

capture :: proc(argv: []string, deadline: time.Tick) -> (output: []u8, code: int, failure: Error) {
	if intrinsics.atomic_load(&interrupted) != 0 {
		return nil, 0, "NATIVE_INTERRUPTED"
	}

	if len(argv) == 0 || !os.is_absolute_path(argv[0]) {
		return nil, 0, "NATIVE_EXEC_FAILED"
	}

	command := make([]cstring, len(argv) + 1)

	for arg, index in argv {
		command[index] = strings.clone_to_cstring(arg)
	}

	environment := make([dynamic]cstring)

	for key in ([]string{"PATH", "LANG", "LC_ALL", "TZ", "TMPDIR"}) {
		if value, exists := os.lookup_env(key, context.allocator); exists {
			append(&environment, strings.clone_to_cstring(fmt.aprintf("%s=%s", key, value)))
		}
	}

	append(&environment, nil)
	pipes: [2]p.FD

	if p.pipe(&pipes) != {} {
		return nil, 0, "NATIVE_EXEC_FAILED"
	}

	defer {
		if pipes[0] >= 0 {
			p.close(pipes[0])
		}; if pipes[1] >= 0 {
			p.close(pipes[1])
		}
	}

	null := p.open("/dev/null", {.RDWR})

	if null < 0 {
		return nil, 0, "NATIVE_EXEC_FAILED"
	}; defer p.close(null)
	pid := p.fork()

	if pid < 0 {
		return nil, 0, "NATIVE_EXEC_FAILED"
	}

	if pid == 0 {
		if p.setsid() < 0 || p.dup2(null, 0) < 0 || p.dup2(null, 2) < 0 || p.dup2(pipes[1], 1) < 0 {
			child_exit(127)
		}

		p.close(null)
		p.close(pipes[0])
		p.close(pipes[1])
		_ = p.execve(command[0], raw_data(command), raw_data(environment))
		child_exit(127)
	}

	p.close(pipes[1])
	pipes[1] = -1

	if p.fcntl(pipes[0], .SETFL, c.int(p.O_NONBLOCK)) < 0 {
		_ = p.kill(pid, p.Signal(p.SIGKILL))
		_ = p.waitpid(pid, nil, {})
		return nil, 0, "NATIVE_EXEC_FAILED"
	}

	status: c.int
	reaped := false
	defer {
		if !reaped {
			_ = p.kill(-pid, p.Signal(p.SIGKILL))
			_ = p.kill(pid, p.Signal(p.SIGKILL))
			_ = p.waitpid(pid, &status, {})
		}
	}

	data := make([dynamic]u8)
	eof := false

	for {
		if intrinsics.atomic_load(&interrupted) != 0 {
			return nil, 0, "NATIVE_INTERRUPTED"
		}

		if time.tick_diff(time.tick_now(), deadline) <= 0 {
			return nil, 0, "NATIVE_DEADLINE"
		}

		descriptor := p.pollfd {
			fd     = pipes[0],
			events = {.IN},
		}

		if !eof {
			ready := p.poll(&descriptor, 1, 20)

			if ready < 0 && p.errno() != .EINTR {
				return nil, 0, "NATIVE_EXEC_FAILED"
			}

			if ready > 0 {
				buffer: [4096]u8
				n := p.read(pipes[0], &buffer[0], len(buffer))

				if n == 0 {
					eof = true
				} else if n < 0 {
					if p.errno() != .EINTR && p.errno() != .EAGAIN {
						return nil, 0, "NATIVE_EXEC_FAILED"
					}
				} else {
					if int(len(data)) + int(n) > 8192 {
						return nil, 0, "NATIVE_OUTPUT_LIMIT"
					}; append(&data, ..buffer[:n])
				}
			}
		}

		info: p.siginfo_t

		if p.waitid(.P_PID, p.id_t(pid), &info, {.NOHANG, .NOWAIT, .EXITED}) < 0 {
			if p.errno() == .EINTR {
				continue
			}; return nil, 0, "NATIVE_EXEC_FAILED"
		}

		if eof && info.si_pid == pid {
			_ = p.kill(-pid, p.Signal(p.SIGKILL))

			if p.waitpid(pid, &status, {}) != pid {
				return nil, 0, "NATIVE_EXEC_FAILED"
			}; reaped = true
			code = int(p.WEXITSTATUS(status)) if p.WIFEXITED(status) else -int(p.WTERMSIG(status))
			return data[:], code, nil
		}

		if eof {
			time.sleep(time.Millisecond)
		}
	}
}

native :: proc(args: Args, state: Value, action: string, deadline: time.Tick) -> (value: Value, failure: Error) {
	bounded_deadline := time.tick_add(
		time.tick_now(),
		min(90 * time.Second, time.tick_diff(time.tick_now(), deadline)),
	)
	digest := binary_hash(text(get(state, "binary"))) or_return

	if digest != text(get(state, "binary_sha256")) {
		return {}, "BINARY_CHANGED"
	}

	_, scope_digest := manifest(args.scope) or_return

	if scope_digest != text(get(state, "scope_sha256")) {
		return {}, "SCOPE_CHANGED"
	}

	output, code := capture(
		{
			text(get(state, "binary")),
			"--scope",
			args.scope,
			"--run-id",
			text(get(state, "run_id")),
			"--action",
			action,
			"--scope-sha256",
			scope_digest,
			"--credential-sha256",
			text(get(state, "credential_sha256")),
		},
		bounded_deadline,
	) or_return
	value = parse(output) or_return
	validate_result(value, code) or_return

	return value, nil
}
save_phase :: proc(args: Args, state: ^Value, phase: string, result: Value = nil) -> Error {
	put(state, "phase", S(phase))

	if strings.has_suffix(phase, "_INTENT") && result == nil {
		remove(state, "last_result")
	}

	if result != nil {
		put(state, "last_result", result)
	}

	return atomic(args.state_dir, "state.json", state^)
}
perform :: proc(
	args: Args,
	state: ^Value,
	action, phase, success: string,
	deadline: time.Tick,
	launcher: Launcher,
) -> (
	reason: string,
	failure: Error,
) {
	save_phase(args, state, phase) or_return
	result, error := launcher(args, state^, action, deadline)
	if error != nil {
		return "NATIVE_OUTCOME_UNKNOWN", nil
	}
	if action == "write" || action == "cleanup" {
		put(state, fmt.aprintf("%s_result", action), result)
	}
	if !boolean(get(result, "ok")) {
		save_phase(args, state, phase, result) or_return
		return "NATIVE_ACTION_FAILED", nil
	}
	cells := text(get(result, "cells"))
	expected := "Owned" if action == "write" else "Empty" if action == "cleanup" else ""
	if cells != "Empty" && cells != "Owned" || expected != "" && cells != expected {
		save_phase(args, state, phase, result) or_return
		return "NATIVE_EVIDENCE_INVALID", nil
	}
	save_phase(args, state, success, result) or_return
	return "", nil
}
run :: proc(args: Args, launcher: Launcher = native) -> (value: Value, failure: Error) {
	if !args.live {
		return {}, "LIVE_OPT_IN_REQUIRED"
	}

	scope, digest := manifest(args.scope) or_return
	credential_name := strings.clone_to_cstring(text(get(scope, "credential_file")))
	defer delete(credential_name)
	credential := p.open(credential_name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})

	if credential < 0 {
		return {}, "PRIVATE_FILE_REQUIRED"
	}
	error := private_fd(credential)
	credential_digest := ""
	if error == nil {
		credential_digest, error = credential_hash_fd(credential)
	}
	p.close(credential)
	if error != nil {
		return {}, error
	}

	owner := locked(args.state_dir) or_return
	defer p.close(owner)
	state := load_state(args.state_dir) or_return
	put(&state, "credential_sha256", S(credential_digest))
	binary := binary_hash(text(get(state, "binary"))) or_return
	_, write_ok := get(state, "allow_write").(j.Boolean)
	if text(get(state, "scope_sha256")) != digest ||
	   !write_ok ||
	   boolean(get(state, "allow_write")) != boolean(get(scope, "allow_write")) ||
	   binary != text(get(state, "binary_sha256")) ||
	   !valid_run_id(text(get(state, "run_id"))) {
		return {}, "RUN_BINDING_MISMATCH"
	}

	deadline := time.tick_add(time.tick_now(), 180 * time.Second)
	phase := text(get(state, "phase"))

	if args.command == "reconcile" {
		if !allowed(phase, {"WRITE_INTENT", "CLEANUP_INTENT", "WRITTEN"}) {
			return {}, "NO_RECONCILABLE_INTENT"
		}

		result := launcher(args, state, "reconcile", deadline) or_return

		if boolean(get(result, "ok")) {
			cells := text(get(result, "cells"))

			if (phase == "WRITE_INTENT" || phase == "WRITTEN") && cells == "Owned" {
				save_phase(args, &state, "WRITTEN", result) or_return
			}

			if phase == "CLEANUP_INTENT" && cells == "Empty" {
				save_phase(args, &state, "COMPLETE", result) or_return
			}
		}

		return receipt(args.state_dir, state, "READ_ONLY_RECONCILIATION")
	}

	if args.command == "cleanup" {
		if phase != "WRITTEN" {
			return {}, "NO_OWNED_CLEANUP"
		}

		reason := perform(args, &state, "cleanup", "CLEANUP_INTENT", "COMPLETE", deadline, launcher) or_return
		return receipt(args.state_dir, state, reason)
	}

	if args.command != "run" || phase != "PREPARED" {
		return {}, "RUN_REQUIRES_REVIEW"
	}

	reason := perform(args, &state, "read", "READ_INTENT", "READ_VERIFIED", deadline, launcher) or_return

	if reason != "" {
		return receipt(args.state_dir, state, reason)
	}

	if !boolean(get(scope, "allow_write")) {
		save_phase(args, &state, "READ_ONLY_QUALIFIED") or_return
		return receipt(args.state_dir, state)
	}

	reason = perform(args, &state, "write", "WRITE_INTENT", "WRITTEN", deadline, launcher) or_return

	if reason != "" {
		return receipt(args.state_dir, state, reason)
	}

	reason = perform(args, &state, "cleanup", "CLEANUP_INTENT", "COMPLETE", deadline, launcher) or_return

	return receipt(args.state_dir, state, reason)
}

execute :: proc(args: Args) -> (value: Value, failure: Error) {
	if args.command == "status" {
		owner := locked(args.state_dir) or_return
		defer p.close(owner)
		state := load_state(args.state_dir) or_return
		return receipt(args.state_dir, state)
	}

	if args.scope == "" {
		return {}, "SCOPE_REQUIRED"
	}

	if args.command == "plan" {
		if args.binary == "" {
			return {}, "BINARY_REQUIRED"
		}; return prepare(args)
	}

	if !allowed(args.command, {"run", "reconcile", "cleanup"}) {
		return {}, "COMMAND_INVALID"
	}

	return run(args)
}
Main :: proc(argv: []string) -> int {
	intrinsics.atomic_store(&interrupted, 0)
	old: [2]p.sigaction_t
	handler: p.sigaction_t
	handler.sa_handler = interrupt
	signals := [2]p.Signal{p.Signal(p.SIGINT), p.Signal(p.SIGTERM)}
	installed := 0

	defer for index in 0 ..< installed {
		_ = p.sigaction(signals[index], &old[index], nil)
	}

	for signal, index in signals {
		if p.sigaction(signal, &handler, &old[index]) != {} {
			fmt.println("{\"schema\":1,\"phase\":\"FAILED\",\"reason\":\"QUALIFICATION_GUARD_FAILED\"}"); return 2
		}

		installed += 1
	}

	args: Args

	if len(argv) > 0 {
		args.command = argv[0]
	}

	valid := allowed(args.command, {"plan", "run", "reconcile", "cleanup", "status"})

	for index := 1; index < len(argv); {
		option := argv[index]

		if option == "--live" {
			args.live = true
			index += 1
			continue
		}

		if index + 1 >= len(argv) {
			valid = false
			break
		}

		switch option {
		case "--scope":
			args.scope = argv[index + 1]
		case "--binary":
			args.binary = argv[index + 1]
		case "--state-dir":
			args.state_dir = argv[index + 1]
		case:
			valid = false
		}

		index += 2
	}

	if !valid || args.state_dir == "" {
		fmt.println("{\"schema\":1,\"phase\":\"FAILED\",\"reason\":\"QUALIFICATION_GUARD_FAILED\"}"); return 2
	}

	value, error := execute(args)

	if error != nil {
		fmt.println("{\"schema\":1,\"phase\":\"FAILED\",\"reason\":\"QUALIFICATION_GUARD_FAILED\"}"); return 2
	}

	data, encode_error := j.marshal(value)

	if encode_error != nil {
		fmt.println("{\"schema\":1,\"phase\":\"FAILED\",\"reason\":\"QUALIFICATION_GUARD_FAILED\"}"); return 2
	}

	fmt.println(string(data))

	return 0 if allowed(text(get(value, "phase")), {"PREPARED", "READ_ONLY_QUALIFIED", "COMPLETE", "WRITTEN"}) else 2
}
