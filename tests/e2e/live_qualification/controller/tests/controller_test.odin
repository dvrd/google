#+feature dynamic-literals
package qualification_test

import q ".."
import j "core:encoding/json"
import "core:crypto"
import "core:mem"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:testing"
import "core:time"

// A forked child holds a copy of every open owner.lock until it execs, so a
// case that forks must not overlap one that takes a state-directory lock.
#assert(#config(ODIN_TEST_THREADS, 0) == 1, "Run with -define:ODIN_TEST_THREADS=1")

Fixture :: struct {
	root, credential: string,
	args:             q.Args,
}
write_file :: proc(path, data: string, executable := false) {
	assert(os.write_entire_file(path, data) == nil)
	mode: p.mode_t = {.IRUSR, .IWUSR}

	if executable {
		mode += {.IXUSR}
	}

	assert(p.chmod(strings.clone_to_cstring(path), mode) == {})
}
json_file :: proc(path: string, value: q.Value) {
	data, e := j.marshal(value)
	assert(e == nil)
	write_file(path, string(data))
}
fixture :: proc(write := false, script := "#!/bin/sh\nexit 0\n") -> Fixture {
	root, e := os.make_directory_temp("", "google-native-controller-", context.allocator)
	assert(e == nil)
	f := Fixture {
		root       = root,
		credential = q.path_join(root, "credential.json"),
	}

	f.args = {
		command   = "run",
		scope     = q.path_join(root, "scope.json"),
		binary    = q.path_join(root, "probe"),
		state_dir = q.path_join(root, "state"),
		live      = true,
	}

	write_file(f.credential, "fake-private-material")
	write_file(f.args.binary, script, true)
	scope := q.O()
	q.put(&scope, "schema", q.I(1))
	q.put(&scope, "credential_file", q.S(f.credential))
	q.put(&scope, "spreadsheet_id", q.S("fixture_spreadsheet"))
	q.put(&scope, "drive_folder_id", q.S("fixture_folder"))
	q.put(&scope, "allow_write", q.B(write))
	json_file(f.args.scope, scope)

	return f
}
outcome :: proc(ok := true, cells := "Empty", effect := "Response_Received") -> q.Value {
	value := q.O()
	q.put(&value, "schema", q.I(1))
	q.put(&value, "ok", q.B(ok))
	q.put(&value, "reason", q.S("None" if ok else "Provider_Error"))
	q.put(&value, "provider_kind", q.S("None" if ok else "HTTP_Failed"))
	q.put(&value, "provider_status", q.I(200 if ok else 0))
	q.put(&value, "write_effect", q.S(effect))
	q.put(&value, "cells", q.S(cells))
	q.put(&value, "requests", q.I(6))
	q.put(&value, "token_exchanges", q.I(2))
	q.put(&value, "trust_kind", q.S("None"))

	return value
}
Fake :: struct {
	t:      ^testing.T,
	mode:   int,
	credential: string,
	calls:  [dynamic]string,
	status: i64,
	kind:   string,
}
launch :: proc(args: q.Args, state: q.Value, action: string, _: time.Tick) -> (value: q.Value, error: q.Error) {
	fake := cast(^Fake)context.user_ptr
	append(&fake.calls, action)
	durable, e := q.load_state(args.state_dir)
	testing.expect(fake.t, e == nil)
	phase := q.text(q.get(durable, "phase"))

	if fake.mode == 12 && action == "read" {
		write_file(fake.credential, "changed-private-material")
		bytes, read_error := q.read_private(fake.credential)
		defer {
			if bytes != nil {
				crypto.zero_explicit(raw_data(bytes), len(bytes))
				delete(bytes)
			}
		}
		if !testing.expect(fake.t, read_error == nil && q.hash(bytes) != q.text(q.get(state, "credential_sha256"))) {
			return {}, "credential digest did not mismatch"
		}
		bad := outcome(false, cells = "Unverified", effect = "Not_Sent")
		q.put(&bad, "reason", q.S("Credential_Error"))
		return bad, nil
	}

	if action != "reconcile" {
		testing.expect_value(
			fake.t,
			phase,
			"READ_INTENT" if action == "read" else "WRITE_INTENT" if action == "write" else "CLEANUP_INTENT",
		)
	}

	if action == "write" && fake.mode == 2 {
		return {}, "fake-private-material"
	}

	good := outcome(cells = "Owned" if action == "write" || action == "reconcile" else "Empty")

	if action == "write" && fake.mode == 1 {
		return outcome(false, effect = "Unknown"), nil
	}

	if action == "cleanup" && fake.mode == 3 {
		return outcome(false, effect = "Unknown"), nil
	}

	if action == "reconcile" && fake.mode == 4 {
		return outcome(false, cells = "Foreign"), nil
	}

	if action == "reconcile" && fake.mode == 3 {
		return outcome(), nil
	}

	if action == "write" && fake.mode == 5 {
		return outcome(), nil
	}

	if action == "write" && fake.mode == 6 {
		return outcome(false, cells = "Unverified"), nil
	}

	if action == "cleanup" && fake.mode == 7 {
		return outcome(false, cells = "Unverified", effect = "Not_Sent"), nil
	}

	if action == "read" && fake.mode == 8 || action == "write" && fake.mode == 9 {
		bad := outcome(false, cells = "Unverified", effect = "Not_Sent" if action == "read" else "Response_Received")
		q.put(&bad, "provider_status", q.I(fake.status))
		q.put(&bad, "provider_kind", q.S(fake.kind))
		return bad, nil
	}

	if action == "reconcile" && fake.mode == 9 {
		return outcome(), nil
	}

	return good, nil
}

with_case :: proc(t: ^testing.T, kind: int) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	f := fixture(kind != 0)
	defer os.remove_all(f.root)

	if kind == 10 {
		os.remove(f.credential)
	}

	prepared, e := q.prepare(f.args)
	testing.expect(t, e == nil)

	if e != nil {
		return
	}

	testing.expect_value(t, q.text(q.get(prepared, "phase")), "PREPARED")
	testing.expect(t, !q.boolean(q.get(prepared, "qualified")))

	if kind == 10 {
		return
	}

	fake := Fake {
		t          = t,
		mode       = kind,
		credential = f.credential,
	}; context.user_ptr = &fake
	result, error := q.run(f.args, launch)
	testing.expect(t, error == nil)

	if error != nil {
		return
	}

	phase := q.text(q.get(result, "phase"))

	switch kind {
	case 0:
		testing.expect_value(t, phase, "READ_ONLY_QUALIFIED")
		testing.expect_value(t, len(fake.calls), 1)
	case 1:
		testing.expect_value(t, phase, "WRITE_INTENT")
		testing.expect(t, !q.boolean(q.get(result, "qualified")))
		_, denied := q.run(f.args, launch)
		testing.expect(t, denied != nil)
		f.args.command = "reconcile"
		result, error = q.run(f.args, launch)
		testing.expect(t, error == nil)
		testing.expect_value(t, q.text(q.get(result, "phase")), "WRITTEN")
		f.args.command = "cleanup"
		result, error = q.run(f.args, launch)
		testing.expect(t, error == nil)
		testing.expect_value(t, q.text(q.get(result, "phase")), "COMPLETE")
		testing.expect_value(t, len(fake.calls), 4)

		for call, index in ([]string {
				"read",
				"write",
				"reconcile",
				"cleanup",
			}) {testing.expect_value(t, fake.calls[index], call)}
	case 2:
		testing.expect_value(t, phase, "WRITE_INTENT")
		testing.expect_value(t, q.text(q.get(result, "reason")), "NATIVE_OUTCOME_UNKNOWN")
		encoded, _ := j.marshal(result)
		testing.expect(t, !strings.contains(string(encoded), "fake-private-material"))
		testing.expect(t, q.get(result, "last_result") == nil || q.text(q.get(result, "last_result")) == "")
	case 3:
		testing.expect_value(t, phase, "CLEANUP_INTENT")
		f.args.command = "reconcile"
		fake.mode = 4
		result, error = q.run(f.args, launch)
		testing.expect(t, error == nil)
		testing.expect_value(t, q.text(q.get(result, "phase")), "CLEANUP_INTENT")
		fake.mode = 3
		result, error = q.run(f.args, launch)
		testing.expect(t, error == nil)
		testing.expect_value(t, q.text(q.get(result, "phase")), "COMPLETE")
	case 5:
		testing.expect_value(t, phase, "WRITE_INTENT")
		testing.expect_value(t, q.text(q.get(result, "reason")), "NATIVE_EVIDENCE_INVALID")
		testing.expect_value(t, len(fake.calls), 2)
	case 6:
		testing.expect_value(t, phase, "WRITE_INTENT")
		testing.expect_value(t, q.text(q.get(q.get(result, "write_result"), "write_effect")), "Response_Received")
		testing.expect_value(t, q.text(q.get(q.get(result, "write_result"), "cells")), "Unverified")
	case 7:
		testing.expect_value(t, phase, "CLEANUP_INTENT")
		testing.expect_value(t, q.text(q.get(q.get(result, "write_result"), "write_effect")), "Response_Received")
		testing.expect_value(t, q.text(q.get(q.get(result, "cleanup_result"), "write_effect")), "Not_Sent")
	case 12:
		testing.expect_value(t, phase, "READ_INTENT")
		testing.expect(t, !q.boolean(q.get(result, "qualified")))
		testing.expect_value(t, len(fake.calls), 1)
	case:
		testing.expect_value(t, phase, "COMPLETE")
		testing.expect_value(t, len(fake.calls), 3)
	}
}

@(test)
credential_digest_mismatch_refuses_probe_success :: proc(t: ^testing.T) {
	with_case(t, 12)
}

@(test)
plan_does_not_open_credentials :: proc(t: ^testing.T) {
	with_case(t, 10)
}
@(test)
read_only_runs_no_mutation :: proc(t: ^testing.T) {
	with_case(t, 0)
}
@(test)
durable_intent_precedes_owned_write_and_cleanup :: proc(t: ^testing.T) {
	with_case(t, 11)
}
@(test)
ambiguous_write_reconciles_without_resending :: proc(t: ^testing.T) {
	with_case(t, 1)
}
@(test)
crashed_launcher_preserves_unknown_redacted_intent :: proc(t: ^testing.T) {
	with_case(t, 2)
}
@(test)
cleanup_unknown_and_foreign_reconciliation :: proc(t: ^testing.T) {
	with_case(t, 3)
}
@(test)
empty_write_evidence_cannot_start_cleanup :: proc(t: ^testing.T) {
	with_case(t, 5)
}
@(test)
acknowledged_write_retained_after_readback_failure :: proc(t: ^testing.T) {
	with_case(t, 6)
}
@(test)
acknowledged_write_retained_after_cleanup_failure :: proc(t: ^testing.T) {
	with_case(t, 7)
}

@(test)
fault_denial_expiry_throttle_never_replay :: proc(t: ^testing.T) {
	for mode in ([]int{8, 9}) {
		for status, index in ([]i64{401, 403, 429}) {
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena)
			previous := context
			context.allocator = mem.dynamic_arena_allocator(&arena)
			kinds := []string{"Unauthorized", "Forbidden", "Rate_Limited"}
			f := fixture(true)
			fake := Fake {
				t      = t,
				mode   = mode,
				status = status,
				kind   = kinds[index],
			}; context.user_ptr = &fake
			_, e := q.prepare(f.args)
			testing.expect(t, e == nil)
			state, state_error := q.load_state(f.args.state_dir)
			testing.expect(t, state_error == nil)
			id := q.text(q.get(state, "run_id"))
			result, error := q.run(f.args, launch)
			testing.expect(t, error == nil)
			testing.expect_value(t, q.text(q.get(result, "phase")), "READ_INTENT" if mode == 8 else "WRITE_INTENT")
			testing.expect(t, !q.boolean(q.get(result, "qualified")))
			_, denied := q.run(f.args, launch)
			testing.expect(t, denied != nil)
			f.args.command = "cleanup"
			_, denied = q.run(f.args, launch)
			testing.expect(t, denied != nil)
			testing.expect_value(t, len(fake.calls), 1 if mode == 8 else 2)

			if mode == 9 {
				f.args.command = "reconcile"
				result, error = q.run(f.args, launch)
				testing.expect(t, error == nil)
				testing.expect_value(t, q.text(q.get(result, "phase")), "WRITE_INTENT")
				testing.expect_value(t, q.text(q.get(result, "run_id")), id)
			}

			os.remove_all(f.root)
			context = previous
			mem.dynamic_arena_destroy(&arena)
		}
	}
}
