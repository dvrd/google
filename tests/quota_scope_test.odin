package tests

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "base:runtime"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/pem"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
google_provider_hints_are_bounded_strict_and_do_not_classify_unrelated_fields :: proc(t: ^testing.T) {
	for item in ([]struct {
			body:     string,
			expected: google.Retry_Hint,
		} {
			{`{"error":{"message":"Quota exhausted"}}`, .Quota},
			{`{"error":{"message":"INTERNAL ERROR"}}`, .Transient},
			{`{"error":{"message":"timed out"}}`, .Transient},
			{`{"error":{"message":"permission denied"}}`, .None},
			{`{"details":"quota","error":{"message":"permission denied"}}`, .None},
			{`{"error":{"message":5}}`, .None},
			{`not-json`, .None},
			{`{"error":{"message":"quota"}} {}`, .None},
			{`{"error":{"message":"quota","message":"other"}}`, .None},
			{`{"error":{"message":"quota",}}`, .None},
		}) {
		testing.expect_value(t, google.retry_response_hint(transmute([]u8)item.body), item.expected)
	}

	large := make([]u8, google.MAX_ERROR_BODY_BYTES + 1)
	defer delete(large)
	testing.expect_value(t, google.retry_response_hint(large), .None)
	deep :: `{"error":{"message":"quota","value":[[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]]}}`
	testing.expect_value(t, google.retry_response_hint(transmute([]u8)string(deep)), .None)
}

@(test)
google_hint_allocation_failure_preserves_primary_error :: proc(t: ^testing.T) {
	previous := context.allocator
	context.allocator = mem.nil_allocator()
	client: google.Client
	error := google.quota_response_error(
		&client,
		503,
		transmute([]u8)string(`{"error":{"message":"quota"}}`),
		100,
		time.tick_now(),
	)
	context.allocator = previous
	testing.expect_value(t, error.kind, .API_Failed)
	testing.expect_value(t, error.status, 503)
	testing.expect_value(t, error.retry_hint, .None)
}

@(test)
google_explicit_gate_is_monotonic_bounded_and_has_no_ambient_effect :: proc(t: ^testing.T) {
	gate: google.Quota_Gate

	for value in ([3]i64{0, -1, 86401}) {
		testing.expect_value(t, google.quota_gate_init(&gate, value).kind, .Invalid_Config)
	}

	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	testing.expect_value(t, google.quota_gate_init(&gate, 5).kind, .Invalid_Config)
	testing.expect_value(t, google.quota_gate_mark(&gate, 100).kind, .None)
	testing.expect_value(t, google.quota_gate_mark(&gate, 99).kind, .None)
	testing.expect(t, google.quota_gate_blocked(&gate, 189))
	testing.expect(t, !google.quota_gate_blocked(&gate, 190))
	client := google.Client {
		quota_gate = &gate,
	}

	testing.expect_value(t, google.quota_request_check(&client, google.SHEETS_URL, 100).kind, .Rate_Limited)
	testing.expect_value(t, google.quota_request_check(&client, google.DRIVE_FILES_URL, 100).kind, .None)
	client.quota_target = .All
	testing.expect_value(t, google.quota_request_check(&client, google.DRIVE_FILES_URL, 100).kind, .Rate_Limited)
	isolated: google.Client
	testing.expect_value(t, google.quota_request_check(&isolated, google.SHEETS_URL, 100).kind, .None)
	testing.expect_value(t, google.quota_gate_mark(&gate, max(i64) - 1).kind, .None)
	testing.expect_value(t, gate.until_s, max(i64))
}

Quota_Provider :: struct {
	calls:   int,
	status:  int,
	body:    string,
	failure: bool,
}
quota_provider :: proc(
	request: http.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Quota_Provider)context.user_ptr
	peer.calls += 1
	if peer.failure {
		return {}, {kind = .IO_Failed, phase = .Read}
	}
	response := surf.Response {
		status    = peer.status,
		allocator = allocator,
	}
	response.body_storage = make([dynamic]u8, 0, len(peer.body), allocator)
	append(&response.body_storage, ..transmute([]u8)peer.body)
	response.body = response.body_storage[:]
	return response, {}
}

@(test)
google_provider_quota_and_transport_errors_never_replay_mutations :: proc(t: ^testing.T) {
	peer := Quota_Provider {
		status = 403,
		body   = `{"error":{"message":"quota exceeded"}}`,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	gate: google.Quota_Gate
	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = quota_provider,
		access_token = "synthetic",
		expires_at   = 10000,
		quota_gate   = &gate,
	}

	_, error := google.authenticated_request(
		&client,
		{method = .POST, url = google.SHEETS_URL + "book:batchUpdate"},
		100,
	)
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, error.kind, .Rate_Limited)
	testing.expect_value(t, error.status, 403)
	testing.expect_value(t, error.retry_hint, .Quota)
	_, blocked := google.authenticated_request(
		&client,
		{method = .POST, url = google.SHEETS_URL + "book:batchUpdate"},
		101,
	)
	testing.expect_value(t, blocked.kind, .Rate_Limited)
	testing.expect_value(t, peer.calls, 1)
	peer.failure = true
	_, failed := google.authenticated_request(
		&client,
		{method = .POST, url = google.SHEETS_URL + "book:batchUpdate"},
		200,
	)
	testing.expect_value(t, failed.kind, .HTTP_Failed)
	testing.expect_value(t, failed.http.phase, .Read)
	testing.expect_value(t, failed.http.kind, .IO_Failed)
	testing.expect_value(t, failed.retry_hint, .None)
	testing.expect_value(t, peer.calls, 2)
}

Scope_Fault_Allocator :: struct {
	base: mem.Allocator,
	deny: bool,
}
scope_fault_allocate :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	location: runtime.Source_Code_Location,
) -> (
	[]u8,
	mem.Allocator_Error,
) {
	state := cast(^Scope_Fault_Allocator)data
	if state.deny && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		return nil, .Out_Of_Memory
	}
	return state.base.procedure(state.base.data, mode, size, alignment, old, old_size, location)
}

@(test)
google_least_privilege_scopes_are_exact_and_failure_preserves_owned_credentials :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect_value(t, google.credentials_refresh_token(&credentials, "id", "secret", "refresh").kind, .None)
	defer google.credentials_clear(&credentials)

	for scope in ([]string {
			google.DRIVE_READONLY_SCOPE,
			google.DRIVE_METADATA_SCOPE,
			google.SHEETS_READONLY_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE,
		}) {
		testing.expect_value(t, google.credentials_set_scope(&credentials, scope).kind, .None)
		testing.expect_value(t, credentials.scope, scope)
	}

	before := credentials.scope

	for scope in ([]string {
			"",
			"unexpected-scope",
			google.SHEETS_SCOPE + " " + google.SHEETS_SCOPE,
			" " + google.SHEETS_SCOPE,
			google.DRIVE_SCOPE + " " + google.DRIVE_READONLY_SCOPE,
			google.SHEETS_SCOPE + " " + google.SHEETS_READONLY_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.SHEETS_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.SHEETS_READONLY_SCOPE,
		}) {
		testing.expect_value(t, google.credentials_set_scope(&credentials, scope).kind, .Invalid_Credentials)
		testing.expect_value(t, credentials.scope, before)
	}

	previous := context.allocator
	context.allocator = mem.nil_allocator()
	failure := google.credentials_set_scope(&credentials, google.DRIVE_READONLY_SCOPE)
	context.allocator = previous
	// Credentials retain their original allocator, independently of current context.
	testing.expect_value(t, failure.kind, .None)
	testing.expect_value(t, credentials.scope, google.DRIVE_READONLY_SCOPE)
	fault := Scope_Fault_Allocator {
		base = context.allocator,
	}

	context.allocator = {
		procedure = scope_fault_allocate,
		data      = &fault,
	}

	owned: google.Credentials
	create_error := google.credentials_refresh_token(&owned, "id", "secret", "refresh")
	context.allocator = previous

	if !testing.expect_value(t, create_error.kind, .None) {
		return
	}

	defer google.credentials_clear(&owned)
	fault.deny = true
	copy_error := google.credentials_set_scope(&owned, google.DRIVE_METADATA_SCOPE)
	testing.expect_value(t, copy_error.kind, .Allocation_Failed)
	testing.expect_value(t, owned.scope, "")
	testing.expect_value(t, owned.client_id, "id")
}

@(test)
google_scoped_file_load_is_atomic_and_signs_only_selected_permissions :: proc(t: ^testing.T) {
	encoded, pem_error := pem.encode("PRIVATE KEY", #load("testdata/import_rsa_openssl_2048.der"))

	if !testing.expect_value(t, pem_error, nil) {
		return
	}

	defer {
		crypto.zero_explicit(raw_data(encoded), len(encoded))
		delete(encoded)
	}

	data, json_error := json.marshal(struct {
		type, client_email, private_key: string,
	}{"service_account", "synthetic@example.test", string(encoded)})
	if !testing.expect_value(t, json_error, nil) {
		return
	}

	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}

	directory, file_error := os.make_directory_temp("", "google-scoped-*", context.allocator)

	if !testing.expect_value(t, file_error, nil) {
		return
	}

	defer {
		os.remove_all(directory)
		delete(directory)
	}

	filename := fmt.aprintf("%s/credentials.json", directory)
	defer delete(filename)
	testing.expect_value(t, os.write_entire_file(filename, data), nil)
	credentials: google.Credentials
	defer google.credentials_clear(&credentials)

	for scope in ([]string {
			google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
		}) {
		testing.expect_value(
			t,
			google.credentials_service_account_file_scoped(&credentials, filename, scope).kind,
			.None,
		)
		// A conflicting request must preserve the exact already-selected JWT scope.
		testing.expect_value(
			t,
			google.credentials_set_scope(&credentials, google.SHEETS_SCOPE + " " + google.SHEETS_READONLY_SCOPE).kind,
			.Invalid_Credentials,
		)
		testing.expect_value(t, credentials.scope, scope)
		assertion, sign_error := google.service_assertion(&credentials, 1700000000)
		if !testing.expect_value(t, sign_error.kind, .None) {
			return
		}
		defer delete(assertion)
		parts := strings.split(assertion, ".")
		defer delete(parts)
		claims, decode_error := base64.decode(parts[1], base64.DEC_URL_TABLE, options = {.No_Padding})
		if !testing.expect_value(t, decode_error, nil) {
			return
		}
		defer delete(claims)
		value, parse_error := google.decode_json(claims)
		if !testing.expect_value(t, parse_error, .None) {
			return
		}
		defer json.destroy_value(value)
		object, object_ok := value.(json.Object)
		if !testing.expect(t, object_ok) {
			return
		}
		actual, _ := object["scope"].(json.String)
		testing.expect_value(t, string(actual), scope)
		before := credentials.client_email
		failure := google.credentials_service_account_file_scoped(
			&credentials,
			"/nonexistent/google-test-no-io",
			"invalid",
		)
		testing.expect_value(t, failure.kind, .Invalid_Credentials)
		testing.expect_value(t, credentials.client_email, before)
		testing.expect_value(t, credentials.scope, scope)
	}
}

Quota_Work :: struct {
	gate:   ^google.Quota_Gate,
	start:  i64,
	failed: bool,
}
quota_parallel_mark :: proc(data: rawptr) {
	work := cast(^Quota_Work)data

	for offset in i64(0) ..< 100 {
		if google.quota_gate_mark(work.gate, work.start + offset).kind != .None {
			work.failed = true
		}
	}
}

@(test)
google_shared_gate_synchronizes_concurrent_provider_observations :: proc(t: ^testing.T) {
	gate: google.Quota_Gate
	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	work: [4]Quota_Work
	workers: [4]^thread.Thread

	for &entry, index in work {
		entry = {
			gate  = &gate,
			start = i64(index) * 100,
		}

		workers[index] = thread.create_and_start_with_data(&entry, quota_parallel_mark, context)

		if !testing.expect(t, workers[index] != nil) {
			for prior in 0 ..< index {
				thread.join(workers[prior])
				thread.destroy(workers[prior])
			}

			return
		}
	}

	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}

	for entry in work {
		testing.expect(t, !entry.failed)
	}

	testing.expect_value(t, gate.until_s, i64(489))
	testing.expect(t, google.quota_gate_blocked(&gate, 488))
	testing.expect(t, !google.quota_gate_blocked(&gate, 489))
}

@(test)
google_shared_quota_observations_preserve_targeted_admission_policy :: proc(t: ^testing.T) {
	peer := Quota_Provider {
		status = 403,
		body   = `{"error":{"message":"quota exceeded"}}`,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	gate: google.Quota_Gate
	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = quota_provider,
		access_token = "synthetic",
		expires_at   = 10000,
		quota_gate   = &gate,
	}

	_, observed := google.authenticated_request(
		&client,
		{method = .POST, url = google.DRIVE_FILES_URL + "/template/copy"},
		100,
	)
	testing.expect_value(t, observed.kind, .Rate_Limited)
	testing.expect_value(t, observed.status, 403)
	testing.expect_value(t, observed.retry_hint, .Quota)
	testing.expect(t, gate.until_s >= 190 && gate.until_s <= 86590)
	_, drive_allowed := google.authenticated_request(
		&client,
		{method = .POST, url = google.DRIVE_FILES_URL + "/template/copy"},
		101,
	)
	testing.expect_value(t, drive_allowed.kind, .Rate_Limited)
	testing.expect_value(t, peer.calls, 2)
	_, sheets_blocked := google.authenticated_request(
		&client,
		{method = .POST, url = google.SHEETS_URL + "book:batchUpdate"},
		102,
	)
	testing.expect_value(t, sheets_blocked.kind, .Rate_Limited)
	testing.expect_value(t, peer.calls, 2)
	client.quota_target = .All
	_, drive_blocked := google.authenticated_request(
		&client,
		{method = .POST, url = google.DRIVE_FILES_URL + "/template/copy"},
		102,
	)
	testing.expect_value(t, drive_blocked.kind, .Rate_Limited)
	testing.expect_value(t, peer.calls, 2)
}

@(test)
quota_client_gate_returns_the_shared_gate_and_tolerates_a_nil_client :: proc(t: ^testing.T) {
	gate: google.Quota_Gate
	client := google.Client {
		quota_gate = &gate,
	}
	other: google.Client
	testing.expect(t, google.quota_client_gate(&client) == &gate)
	testing.expect(t, google.quota_client_gate(&other) == nil)
	testing.expect(t, google.quota_client_gate(nil) == nil)
}
