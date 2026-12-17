package main

import q "controller"
import google "shared:google"
import "core:io"
import "shared:async"
import "shared:surf"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import p "core:sys/posix"
import "core:testing"
import "core:time"

TEST_RUN :: "0123456789abcdef0123456789abcdef"
TEST_SCOPE :: Scope {
	credential_file = "/fixture/not-opened.json",
	spreadsheet_id  = "fixture_sheet",
	drive_folder_id = "fixture_folder",
	allow_write     = true,
}
Fixture :: struct {
	t:                                                                   ^testing.T,
	cells:                                                               Cells,
	posts, tokens:                                                       int,
	wrong_parent, wrong_name, wrong_tab, unknown_write, malformed_write: bool,
	readback_failure:                                                    bool,
	readback_wrong_range, readback_foreign, readback_wrong_cells:        bool,
	clock_seconds:                                                       i64,
	waits:                                                               int,
	clock_stalled, expiry_refresh_fails:                                 bool,
}

fixture_response :: proc(body: string, allocator: mem.Allocator) -> (surf.Response, surf.HTTP_Error) {
	response := surf.Response {
		status    = .OK,
		allocator = allocator,
	}

	response.body_storage = make([dynamic]u8, 0, len(body), allocator)
	append(&response.body_storage, ..transmute([]u8)body)
	response.body = response.body_storage[:]

	return response, {}
}

fixture_execute :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Probe_Context)context.user_ptr
	fixture := cast(^Fixture)peer.data
	testing.expect(fixture.t, !config.allow_http && config.max_redirects == 0 && !config.http3)
	testing.expect(fixture.t, config.max_body_size == 128 << 10 && config.timeout <= 10 * time.Second)
	if request.url == google.TOKEN_URL {
		fixture.tokens += 1

		if fixture.expiry_refresh_fails && fixture.tokens == 2 {
			return {}, {cause = io.Error.Unknown, write_effect = .Not_Sent}
		}

		return fixture_response(
			`{"access_token":"fixture-token",` + `"token_type":"Bearer","expires_in":3600}`,
			allocator,
		)
	}
	if strings.contains(request.url, "/drive/v3/files/") {
		id, mime, parent := "fixture_folder", google.DRIVE_FOLDER_MIME, ""

		if strings.contains(request.url, "fixture_sheet?") {
			id, mime = "fixture_sheet", "application/vnd.google-apps.spreadsheet"
			parent = "wrong_folder" if fixture.wrong_parent else "fixture_folder"
		}

		name := "wrong_name" if fixture.wrong_name else QUALIFICATION_NAME
		body := strings.concatenate(
			{
				`{"id":"`,
				id,
				`","name":"`,
				name,
				`","mimeType":"`,
				mime,
				`","trashed":false,"parents":["`,
				parent,
				`"]}`,
			},
		)
		defer delete(body)
		return fixture_response(body, allocator)
	}

	if strings.contains(request.url, "includeGridData=false") {
		title := "wrong_tab" if fixture.wrong_tab else QUALIFICATION_TAB
		body := strings.concatenate(
			{`{"spreadsheetId":"fixture_sheet",` + `"sheets":[{"properties":{"title":"`, title, `"}}]}`},
		)
		defer delete(body)
		return fixture_response(body, allocator)
	}

	if request.method == .POST {
		fixture.posts += 1
		testing.expect(fixture.t, strings.contains(string(request.body), `"valueInputOption":"RAW"`))
		testing.expect(fixture.t, strings.contains(string(request.body), QUALIFICATION_RANGE))
		fixture.cells = .Empty if strings.contains(string(request.body), `"values":[["",""]]`) else .Owned

		if fixture.unknown_write {
			return {}, {cause = io.Error.Unknown, write_effect = .Unknown}
		}

		if fixture.malformed_write {
			return fixture_response(`{"spreadsheetId":"fixture_sheet"}`, allocator)
		}

		return fixture_response(
			`{"spreadsheetId":"fixture_sheet","totalUpdatedRows":1,` +
			`"totalUpdatedColumns":2,"totalUpdatedCells":2,"totalUpdatedSheets":1}`,
			allocator,
		)
	}

	if fixture.readback_failure && fixture.posts > 0 {
		return {}, {cause = io.Error.Unknown, write_effect = .Not_Sent}
	}

	if fixture.posts > 0 {
		if fixture.readback_wrong_range {
			return fixture_response(`{"range":"Other!A1:B1","majorDimension":"ROWS"}`, allocator)
		}

		if fixture.readback_foreign {
			fixture.cells = .Foreign
		}

		if fixture.readback_wrong_cells {
			fixture.cells = .Empty if peer.action == .Write else .Owned
		}
	}

	if fixture.cells == .Empty {
		return fixture_response(`{"range":"WebtoolsQualification!A1:B1",` + `"majorDimension":"ROWS"}`, allocator)
	}

	value := "foreign-private-value" if fixture.cells == .Foreign else TEST_RUN
	body := strings.concatenate(
		{`{"range":"WebtoolsQualification!A1:B1",` + `"values":[["`, value, `","`, QUALIFICATION_VALUE, `"]]}`},
	)
	defer delete(body)
	return fixture_response(body, allocator)
}

fixture_utc :: proc(data: rawptr) -> i64 {
	return (cast(^Fixture)data).clock_seconds
}
fixture_wait :: proc(data: rawptr, duration: time.Duration) {
	fixture := cast(^Fixture)data
	assert(duration == 2 * time.Second)
	fixture.waits += 1

	if !fixture.clock_stalled {
		fixture.clock_seconds += 2
	}
}

fixture_probe :: proc(t: ^testing.T, fixture: ^Fixture, action: Action, allow_write := true) -> Result {
	credentials: google.Credentials
	error := google.credentials_refresh_token(&credentials, "fixture", "fixture", "fixture")
	testing.expect_value(t, error.kind, .None)
	defer google.credentials_clear(&credentials)
	scope := TEST_SCOPE
	scope.allow_write = allow_write
	fixture.clock_seconds = 1700000000
	peer := Probe_Context {
		scope    = scope,
		action   = action,
		data     = fixture,
		execute  = fixture_execute,
		utc_now  = fixture_utc,
		wait     = fixture_wait,
		deadline = time.tick_add(time.tick_now(), 5 * time.Second),
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = guarded_execute,
		cache_allocator = context.allocator,
	}

	defer google.client_clear(&client)
	return probe(&client, scope, action, TEST_RUN, 1700000000)
}

@(test)
scope_rejects_ambiguous_nested_and_unallowlisted_configuration :: proc(t: ^testing.T) {
	for input in ([]string {
			`{}`,
			`{"schema":1,"schema":1}`,
			`{"x":[[[[[]]]]]}`,
			`{} {}`,
			`{"schema":1,"credential_file":"relative","spreadsheet_id":"a",` +
			`"drive_folder_id":"b","allow_write":false}`,
		}) {
		_, _, valid := scope_decode(transmute([]u8)input)
		testing.expect(t, !valid)
	}

	input ::
		`{"schema":1,"credential_file":"/fixture/not-read.json",` +
		`"spreadsheet_id":"fixture_sheet","drive_folder_id":"fixture_folder","allow_write":false}`
	scope, document, valid := scope_decode(transmute([]u8)string(input))

	if valid {
		defer json.destroy_value(document)
	}

	testing.expect(t, valid && !scope.allow_write)
}

@(test)
read_gate_uses_sdk_cache_expiry_boundary_with_fake_clock_without_mutation :: proc(t: ^testing.T) {
	fixture := Fixture {
		t     = t,
		cells = .Empty,
	}

	result := fixture_probe(t, &fixture, .Read, false)
	testing.expect(t, result.ok && result.cells == .Empty)
	testing.expect_value(t, fixture.posts, 0)
	testing.expect_value(t, fixture.tokens, 2)
	testing.expect_value(t, fixture.waits, 1)
	testing.expect_value(t, fixture.clock_seconds, i64(1700000002))
}

@(test)
resource_mismatch_and_foreign_cells_cannot_be_overwritten :: proc(t: ^testing.T) {
	for mode in 0 ..< 4 {
		fixture := Fixture {
			t            = t,
			wrong_parent = mode == 0,
			wrong_name   = mode == 1,
			wrong_tab    = mode == 2,
			cells        = .Foreign if mode == 3 else .Empty,
		}

		result := fixture_probe(t, &fixture, .Write)
		testing.expect(t, !result.ok)
		testing.expect_value(t, fixture.posts, 0)
	}
}

@(test)
owned_write_readback_and_cleanup_have_bounded_exact_mutations :: proc(t: ^testing.T) {
	fixture := Fixture {
		t     = t,
		cells = .Empty,
	}

	written := fixture_probe(t, &fixture, .Write)
	testing.expect(t, written.ok && written.cells == .Owned)
	repeated := fixture_probe(t, &fixture, .Write)
	testing.expect(t, repeated.ok && repeated.cells == .Owned)
	testing.expect_value(t, fixture.posts, 1)
	cleared := fixture_probe(t, &fixture, .Cleanup)
	testing.expect(t, cleared.ok && cleared.cells == .Empty)
	testing.expect_value(t, fixture.posts, 2)
}

@(test)
ambiguous_write_is_not_replayed_and_reconciliation_is_read_only :: proc(t: ^testing.T) {
	fixture := Fixture {
		t             = t,
		cells         = .Empty,
		unknown_write = true,
	}

	result := fixture_probe(t, &fixture, .Write)
	testing.expect(t, !result.ok && result.write_effect == .Unknown)
	testing.expect_value(t, fixture.posts, 1)
	observed := fixture_probe(t, &fixture, .Reconcile)
	testing.expect(t, observed.ok && observed.cells == .Owned)
	testing.expect_value(t, fixture.posts, 1)
}

@(test)
readonly_scope_and_malformed_write_result_never_claim_success :: proc(t: ^testing.T) {
	fixture := Fixture {
		t     = t,
		cells = .Empty,
	}

	blocked := fixture_probe(t, &fixture, .Write, false)
	testing.expect_value(t, blocked.reason, .Write_Disabled)
	testing.expect_value(t, fixture.posts, 0)
	fixture.malformed_write = true
	rejected := fixture_probe(t, &fixture, .Write)
	testing.expect(t, !rejected.ok && rejected.reason == .Response_Mismatch)
	testing.expect_value(t, fixture.posts, 1)
}

@(test)
native_guard_rejects_wrong_hosts_resources_methods_and_exhausted_budget :: proc(t: ^testing.T) {
	peer := Probe_Context {
		scope    = TEST_SCOPE,
		action   = .Read,
		deadline = time.tick_add(time.tick_now(), time.Second),
	}

	for request in ([]surf.Request {
			{method = .GET, url = "http://sheets.googleapis.com"},
			{method = .GET, url = "https://evil.invalid/"},
			{method = .GET, url = google.SHEETS_URL + "foreign_sheet/values/A1"},
			{method = .POST, url = google.SHEETS_URL + "fixture_sheet/values:batchUpdate"},
		}) {
		testing.expect(t, !request_allowed(&peer, request))
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	peer.requests = 24
	_, error := guarded_execute({method = .POST, url = google.TOKEN_URL}, {}, context.allocator)
	testing.expect(t, surf.error_cause(error) == async.General_Error.Invalid_Config && error.write_effect == .Not_Sent)
}

@(test)
successful_mutation_evidence_survives_a_readback_request_not_sent :: proc(t: ^testing.T) {
	for action in ([]Action{.Write, .Cleanup}) {
		fixture := Fixture {
			t                = t,
			readback_failure = true,
			cells            = .Owned if action == .Cleanup else .Empty,
		}

		result := fixture_probe(t, &fixture, action)
		testing.expect(t, !result.ok)
		testing.expect_value(t, fixture.posts, 1)
		testing.expect_value(t, result.write_effect, .Response_Received)
		testing.expect_value(t, result.cells, .Unverified)
	}
}

@(test)
successful_mutation_evidence_survives_range_content_and_cleanup_mismatch :: proc(t: ^testing.T) {
	for action in ([]Action{.Write, .Cleanup}) {
		for mode in 0 ..< 3 {
			fixture := Fixture {
				t                    = t,
				cells                = .Owned if action == .Cleanup else .Empty,
				readback_wrong_range = mode == 0,
				readback_foreign     = mode == 1,
				readback_wrong_cells = mode == 2,
			}

			result := fixture_probe(t, &fixture, action)
			testing.expect(t, !result.ok)
			testing.expect_value(t, fixture.posts, 1)
			testing.expect_value(t, result.write_effect, .Response_Received)
			testing.expect_value(t, result.cells, .Foreign if mode == 1 else .Unverified)
		}
	}
}

@(test)
native_http_configuration_keeps_explicit_system_roots_until_client_cleanup :: proc(t: ^testing.T) {
	roots: async.Cert_Pool
	defer async.cert_pool_destroy(&roots)

	if !testing.expect(t, trust_error(async.cert_pool_load_system(&roots)) == .None && roots.count > 0) {
		return
	}

	count := roots.count
	config := probe_http_config(&roots)
	testing.expect(t, config.tls.roots == &roots)
	client := google.Client {
		http_config = config,
	}

	google.client_clear(&client)
	testing.expect_value(t, roots.count, count)
}

@(test)
unloaded_roots_select_the_platform_and_trust_load_failure_is_typed_unsent :: proc(t: ^testing.T) {
	testing.expect(t, probe_http_config(nil).tls.roots == nil)

	testing.expect_value(t, trust_error(false, nil), Trust_Error.Invalid_Roots)
	testing.expect_value(t, trust_error(false, async.TLS_General_Error.Limit_Exceeded), Trust_Error.Limit_Exceeded)
	result := probe_trust_error(.Invalid_Roots)
	testing.expect(t, !result.ok && result.reason == .Trust_Root_Error)
	testing.expect_value(t, result.trust_kind, .Invalid_Roots)
	testing.expect_value(t, result.write_effect, .Not_Sent)
	testing.expect_value(t, result.cells, .Unverified)
	testing.expect_value(t, result.requests, 0)
}

@(test)
read_expiry_gate_rejects_stalled_time_and_failed_exchange_without_write :: proc(t: ^testing.T) {
	for failed_refresh in ([]bool{false, true}) {
		fixture := Fixture {
			t                    = t,
			cells                = .Empty,
			clock_stalled        = !failed_refresh,
			expiry_refresh_fails = failed_refresh,
		}

		result := fixture_probe(t, &fixture, .Read, false)
		testing.expect(t, !result.ok)
		testing.expect_value(t, result.reason, .Provider_Error if failed_refresh else .Response_Mismatch)
		testing.expect_value(t, fixture.tokens, 2 if failed_refresh else 1)
		testing.expect_value(t, fixture.posts, 0)
		testing.expect_value(t, fixture.waits, 1)
	}
}

@(test)
probe_permissions_select_exact_readonly_or_write_pairs :: proc(t: ^testing.T) {
	testing.expect_value(t, probe_permissions(false), google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE)
	testing.expect_value(t, probe_permissions(true), google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE)
}

// The controller accepts only the names it lists. Every value the probe can
// report, in every enum field of its result, must be one of them, so a new
// google, surf or probe value fails here instead of on a live run.
@(test)
controller_accepts_every_result_value_the_probe_can_print :: proc(t: ^testing.T) {
	results := make([dynamic]Result)
	defer delete(results)

	for reason in Reason {
		append(&results, Result{schema = 1, reason = reason})
	}

	for kind in google.Error_Kind {
		append(&results, Result{schema = 1, provider_kind = kind})
	}

	for kind in Trust_Error {
		append(&results, Result{schema = 1, trust_kind = kind})
	}

	for effect in surf.HTTP_Write_Effect {
		append(&results, Result{schema = 1, write_effect = effect})
	}

	for cells in Cells {
		append(&results, Result{schema = 1, cells = cells})
	}

	for result in results {
		data, encode_error := json.marshal(result, {use_enum_names = true})

		if !testing.expect_value(t, encode_error, nil) {
			continue
		}

		defer delete(data)
		// The controller parses into the arena it runs on; here that is the
		// temporary allocator, freed after every result.
		defer free_all(context.temp_allocator)
		refused := result_refused(data)
		testing.expectf(t, refused == nil, "the controller refuses %s: %v", string(data), refused)
	}
}

result_refused :: proc(data: []u8) -> q.Error {
	context.allocator = context.temp_allocator
	value := q.parse(data) or_return

	return q.validate_result(value, 2)
}

// The probe refuses a credential whose bytes differ from the digest the
// controller computed, before any trust or network work, and refuses a file
// that is not private even when the digest matches.
@(test)
probe_refuses_credential_digest_mismatch_and_non_private_file :: proc(t: ^testing.T) {
	root, temp_error := os.make_directory_temp("", "google-probe-credential-", context.allocator)
	if !testing.expect_value(t, temp_error, nil) {
		return
	}
	defer delete(root)
	defer os.remove_all(root)

	path := q.path_join(root, "credential.json")
	defer delete(path)
	material := "fake-private-material"
	testing.expect_value(t, os.write_entire_file(path, material), nil)
	name := strings.clone_to_cstring(path)
	defer delete(name)
	testing.expect(t, p.chmod(name, {.IRUSR, .IWUSR}) == {})

	digest := q.hash(transmute([]u8)material)
	defer delete(digest)
	other := q.hash(transmute([]u8)string("changed-private-material"))
	defer delete(other)

	scope := TEST_SCOPE
	scope.credential_file = path
	result := probe_live(scope, .Read, TEST_RUN, other)
	testing.expect(t, !result.ok)
	testing.expect_value(t, result.reason, Reason.Credential_Error)
	testing.expect_value(t, result.requests, 0)

	testing.expect(t, p.chmod(name, {.IRUSR, .IWUSR, .IRGRP}) == {})
	result = probe_live(scope, .Read, TEST_RUN, digest)
	testing.expect(t, !result.ok)
	testing.expect_value(t, result.reason, Reason.Credential_Error)
	testing.expect_value(t, result.requests, 0)
}
