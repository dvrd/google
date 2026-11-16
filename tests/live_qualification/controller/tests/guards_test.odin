#+feature dynamic-literals
package qualification_test

import q ".."
import j "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
private_schema_binding_and_singleton_guards :: proc(t: ^testing.T) {
	for kind in 0 ..< 20 {
		arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena)
		previous := context; context.allocator = mem.dynamic_arena_allocator(&arena)
		f := fixture(); scope, _, e := q.manifest(f.args.scope); testing.expect(t, e == nil)
		switch kind {
		case 0:
			q.put(&scope, "endpoint", q.S("https://evil.invalid"))
		case 1:
			q.put(&scope, "allow_write", q.I(1))
		case 2:
			q.put(&scope, "spreadsheet_id", q.S("REPLACE_WITH_ID"))
		case 3:
			q.put(&scope, "drive_folder_id", q.get(scope, "spreadsheet_id"))
		case 4:
			q.put(&scope, "credential_file", q.S("../private.json"))
		case:
		}
		if kind <= 4 {
			json_file(f.args.scope, scope); _, _, bad := q.manifest(f.args.scope)
			testing.expect(t, bad != nil)
		} else if kind == 5 {
			write_file(f.args.scope, "{\"schema\":1,\"schema\":1}")
			_, _, bad := q.manifest(f.args.scope); testing.expect(t, bad != nil)
		} else if kind == 6 {
			p.chmod(strings.clone_to_cstring(f.args.scope), {.IRUSR, .IWUSR, .IRGRP, .IROTH})
			_, _, bad := q.manifest(f.args.scope); testing.expect(t, bad != nil)
		} else if kind == 11 {
			alias := q.path_join(f.root, "alias.json")
			testing.expect(
				t,
				p.symlink(
					strings.clone_to_cstring(f.args.scope),
					strings.clone_to_cstring(alias),
				) ==
				{},
			); _, _, bad := q.manifest(alias); testing.expect(t, bad != nil)
		} else if kind == 16 {
			alias := q.path_join(f.root, "hardlink.json")
			testing.expect(
				t,
				p.link(strings.clone_to_cstring(f.args.scope), strings.clone_to_cstring(alias)) ==
				{},
			); _, _, bad := q.manifest(alias); testing.expect(t, bad != nil)
		} else if kind == 17 {
			_, _, bad := q.manifest("scope.json"); testing.expect(t, bad != nil)
		} else if kind == 19 {
			testing.expect(t,p.chmod(strings.clone_to_cstring(f.args.scope), {.IRUSR,.IWUSR,.ISVXT})=={})
			_,_,bad:=q.manifest(f.args.scope);testing.expect(t,bad!=nil)
		} else {
			_, plan_error := q.prepare(f.args); testing.expect(t, plan_error == nil)
			if kind == 7 {
				q.put(&scope, "spreadsheet_id", q.S("changed_fixture_sheet"))
				json_file(f.args.scope, scope)
			}
			if kind == 8 {
				write_file(f.args.binary, "#!/bin/sh\nexit 1\n", true)
			}
			if kind == 9 {
				f.args.live = false
			}
			if kind == 10 {
				owner, lock_error := q.locked(f.args.state_dir)
				testing.expect(t, lock_error == nil); _, bad := q.run(f.args)
				testing.expect(t, bad != nil); p.close(owner)
			} else if kind == 12 {
				_, bad := q.prepare(f.args); testing.expect(t, bad != nil)
			} else {
				if kind == 13 {
					state, state_error := q.load_state(f.args.state_dir)
					testing.expect(t, state_error == nil); q.put(&state, "run_id", q.S("wrong"))
					q.atomic(f.args.state_dir, "state.json", state)
				}
				if kind == 14 {
					p.chmod(
						strings.clone_to_cstring(f.credential),
						{.IRUSR, .IWUSR, .IRGRP, .IROTH},
					)
				}
				if kind == 15 {
					p.chmod(
						strings.clone_to_cstring(f.args.state_dir),
						{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH},
					)
				}
				if kind == 18 {
					f.args.command = "cleanup"
				}
				_, bad := q.run(f.args); testing.expect(t, bad != nil)
			}
		}
		os.remove_all(f.root); context = previous; mem.dynamic_arena_destroy(&arena)
	}
}

@(test)
strict_json_duplicate_aliases_overflow_and_documents :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena)
	previous := context; context.allocator = mem.dynamic_arena_allocator(&arena)
	defer {context = previous; mem.dynamic_arena_destroy(&arena)}
	for data in ([]string {
			"{\"a\":1,\"a\":2}",
			"{\"a\":1,\"\\u0061\":2}",
			"{} {}",
			"[1,]",
			"[9223372036854775808]",
			"[1e999]",
			"[NaN]",
			"{key:1}",
		}) {
		_, e := q.parse(transmute([]u8)data); testing.expect(t, e != nil, data)
	}
	_, e := q.parse(transmute([]u8)string("{\"a\":{\"a\":1},\"b\":2}"))
	testing.expect(t, e == nil)
}

@(test)
real_child_output_deadline_and_trust_redaction :: proc(t: ^testing.T) {
	for kind in 0 ..< 6 {
		arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&arena)
		previous := context; context.allocator = mem.dynamic_arena_allocator(&arena)
		script := "#!/bin/sh\nprintf '%s' 'fake-private-material'\nexit 2\n"
		if kind == 0 {
			script = "#!/bin/sh\ndd if=/dev/zero bs=10000 count=1 2>/dev/null\n"
		}
		if kind == 1 {
			script = "#!/bin/sh\nsleep 10\n"
		}
		if kind >= 2 {
			value := outcome(false, cells = "Unverified", effect = "Not_Sent")
			q.put(&value, "reason", q.S("Trust_Root_Error"))
			q.put(&value, "provider_kind", q.S("None")); q.put(&value, "requests", q.I(0))
			q.put(&value, "token_exchanges", q.I(0))
			q.put(
				&value,
				"trust_kind",
				q.S("Read_Failed" if kind == 2 else "fake_private_trust_material"),
			)
			if kind == 4 {
				q.put(&value, "schema", q.B(true))
			}
			if kind == 5 {
				value = outcome(); q.put(&value, "ok", q.B(false))
			}
			data, _ := j.marshal(value)
			script = fmt.aprintf(
				"#!/bin/sh\nprintf '%%s\\n' '%s'\nexit %d\n",
				data,
				0 if kind == 5 else 2,
			)
		}
		f := fixture(false, script); _, plan_error := q.prepare(f.args)
		testing.expect(t, plan_error == nil)
		if kind == 1 {
			state, state_error := q.load_state(f.args.state_dir)
			testing.expect(t, state_error == nil)
			started := time.tick_now()
			_, native_error := q.native(
				f.args,
				state,
				"read",
				time.tick_add(started, 150 * time.Millisecond),
			)
			testing.expect(t, native_error == q.Error("NATIVE_DEADLINE"))
			testing.expect(t, time.tick_diff(started, time.tick_now()) < 2 * time.Second)
		} else {
			result, e := q.run(f.args); testing.expect(t, e == nil)
			testing.expect_value(t, q.text(q.get(result, "phase")), "READ_INTENT")
			testing.expect(t, !q.boolean(q.get(result, "qualified")))
			receipt, read_error := os.read_entire_file(
				q.path_join(f.args.state_dir, "receipt.json"),
				context.allocator,
			); testing.expect(t, read_error == nil)
			testing.expect(
				t,
				!strings.contains(string(receipt), "fake-private-material") &&
				!strings.contains(string(receipt), "fake_private_trust_material"),
			)
			if kind == 2 {
				testing.expect_value(
					t,
					q.text(q.get(q.get(result, "last_result"), "trust_kind")),
					"Read_Failed",
				)
			}
		}
		os.remove_all(f.root); context = previous; mem.dynamic_arena_destroy(&arena)
	}
}
