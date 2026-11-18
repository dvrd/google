package tests

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
strict_json_rejects_ambiguous_and_unrepresentable_values :: proc(t: ^testing.T) {
	for input in ([]string {
			`{} {}`,
			`{} trailing`,
			`{"value":1,"value":2}`,
			`{"outer":{"value":1,"value":2}}`,
			`{"value":9223372036854775808}`,
			`{"value":1e9999}`,
			`{"value":NaN}`,
			`{"value":Infinity}`,
			`{"value":01}`,
			`{"value":1,}`,
			`{'value':1}`,
			`/*comment*/{}`,
			`{"value":[1,]}`,
			`{"value":`,
		}) {
		value, error := google.decode_json(transmute([]u8)input)
		testing.expect(t, error != .None, input)
		if error == .None {
			json.destroy_value(value)
		}
	}
}

@(test)
strict_json_preserves_types_and_full_document_ownership :: proc(t: ^testing.T) {
	value, error := google.decode_json(
		transmute([]u8)string(` {"integer":9223372036854775807,"float":1.5,"text":"\u00e9"} `),
	)

	if !testing.expect(t, error == .None, "strict valid JSON") {
		return
	}

	defer json.destroy_value(value)
	object, object_ok := value.(json.Object)

	if !testing.expect(t, object_ok) {
		return
	}

	integer, integer_ok := object["integer"].(json.Integer)
	testing.expect(t, integer_ok && integer == max(i64), "integer stays exact")
	floating, float_ok := object["float"].(json.Float)
	testing.expect(t, float_ok && floating == 1.5)
	text, text_ok := object["text"].(json.String)
	testing.expect(t, text_ok && text == "é")
}

Fixture :: struct {
	t:        ^testing.T,
	calls:    int,
	response: string,
	status:   int,
}

fake_http :: proc(
	request: http.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	fixture := cast(^Fixture)context.user_ptr
	fixture.calls += 1
	testing.expect(
		fixture.t,
		config.max_redirects == 0 && !config.allow_http,
		"credentials cannot follow redirects or use HTTP",
	)
	testing.expect(fixture.t, strings.has_prefix(request.url, "https://"))
	response := surf.Response {
		status    = fixture.status,
		allocator = allocator,
	}
	response.body_storage = make([dynamic]u8, 0, len(fixture.response), allocator)
	append(&response.body_storage, ..transmute([]u8)fixture.response)
	response.body = response.body_storage[:]
	return response, {}
}

@(test)
refresh_uses_surf_contract_and_cleans_owned_responses :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	fixture := Fixture {
		t        = t,
		response = `{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}`,
		status   = 200,
	}

	previous := context.user_ptr
	context.user_ptr = &fixture
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = fake_http,
		cache_allocator = context.allocator,
	}

	defer google.client_clear(&client)
	token, error := google.access_token(&client, 100)
	testing.expect(t, error.kind == .None && token == "fixture-token")
	cached, cache_error := google.access_token(&client, 101)
	testing.expect(t, cache_error.kind == .None && cached == token && fixture.calls == 1)
	fixture.response = `{"access_token":"bad","token_type":"Bearer","expires_in":3600} {}`
	token, error = google.access_token(&client, 4000)
	testing.expect(
		t,
		token == "" && error.kind == .Invalid_Response && fixture.calls == 2,
		"trailing JSON is not a token response",
	)
}

@(test)
sheets_and_drive_reuse_owned_documents_without_live_providers :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	fixture := Fixture {
		t        = t,
		response = `{"range":"Sheet1!A1","majorDimension":"ROWS","values":[["fixture"]]}`,
		status   = 200,
	}

	previous := context.user_ptr
	context.user_ptr = &fixture
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = fake_http,
		cache_allocator = context.allocator,
	}

	defer google.client_clear(&client)
	_, token_error := google.access_token_store(
		&client,
		100,
		transmute([]u8)string(`{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}`),
	)
	testing.expect(t, token_error.kind == .None)
	values, sheet_error := google.sheets_values_get(&client, "fixture", "Sheet1!A1", 101)

	if testing.expect(t, sheet_error.kind == .None, "sheets fixture") {
		google.values_destroy(&values)
	}

	fixture.response = `{"files":[{"id":"fixture","name":"example"}]}`
	document, drive_error := google.drive_files_list(&client, "trashed=false", 101)

	if testing.expect(t, drive_error.kind == .None, "drive fixture") {
		google.document_destroy(&document)
	}

	fixture.response = `{"files":[]} garbage`
	_, error := google.drive_files_list(&client, "trashed=false", 101)
	testing.expect(t, error.kind == .Invalid_Response)
	testing.expect(t, fixture.calls == 3)
}

@(test)
credential_file_rejects_oversized_and_malformed_input :: proc(t: ^testing.T) {
	file, open_error := os.create_temp_file("", "google-credential-fixture-*")

	if !testing.expect(t, open_error == nil) {
		return
	}

	path := strings.clone(os.name(file))
	defer delete(path)
	defer os.remove(path)
	data := make([]u8, 65537)
	defer delete(data)

	for &byte in data {
		byte = ' '
	}

	count, write_error := os.write(file, data)
	os.close(file)

	if !testing.expect(t, write_error == nil && count == len(data)) {
		return
	}

	credentials: google.Credentials
	defer google.credentials_clear(&credentials)
	error := google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Credentials, "file is rejected above 64KiB")
	testing.expect(t, os.write_entire_file(path, `{"type":"service_account"} {}`) == nil)
	error = google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Credentials, "strict JSON applies to credential files")
	testing.expect(
		t,
		os.write_entire_file(
			path,
			`{"type":"service_account","client_email":"fixture@example.test","private_key":"bad"}`,
		) ==
		nil,
	)
	error = google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Private_Key, "malformed PEM is rejected")
}

@(test)
unauthorized_writes_are_not_replayed_and_token_bodies_are_bounded :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	fixture := Fixture {
		t        = t,
		response = `{}`,
		status   = 401,
	}

	previous := context.user_ptr
	context.user_ptr = &fixture
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = fake_http,
		cache_allocator = context.allocator,
	}

	defer google.client_clear(&client)
	_, token_error := google.access_token_store(
		&client,
		100,
		transmute([]u8)string(`{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}`),
	)
	testing.expect(t, token_error.kind == .None)
	_, error := google.authenticated_request(&client, {method = .POST, url = google.DRIVE_FILES_URL}, 101)
	testing.expect(
		t,
		error.kind == .Unauthorized && fixture.calls == 1 && client.access_token == "",
		"401 clears cache without replaying the write",
	)
	oversized := make([]u8, 65537)
	defer delete(oversized)
	_, error = google.access_token_store(&client, 102, oversized)
	testing.expect(
		t,
		error.kind == .Invalid_Response && client.access_token == "",
		"oversized token response cannot populate cache",
	)
}
