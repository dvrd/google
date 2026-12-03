package integration

import google "shared:google"
import surf "shared:surf"
import "core:mem"
import "core:strings"
import "core:testing"

Sheets_Write_Peer :: struct {
	base:     mem.Allocator,
	calls:    int,
	bodies:   [2][1024]u8,
	body_lens: [2]int,
	urls:     [2][512]u8,
	url_lens: [2]int,
}

sheets_write_http :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Sheets_Write_Peer)context.user_ptr
	index := peer.calls
	peer.calls += 1
	if index < len(peer.bodies) {
		peer.body_lens[index] = copy(peer.bodies[index][:], request.body)
		peer.url_lens[index] = copy(peer.urls[index][:], request.url)
	}
	response := surf.Response{status = 200, allocator = peer.base}
	response_body := string(`{"spreadsheetId":"fixture"}`)
	response.body_storage = make([dynamic]u8, 0, len(response_body), peer.base)
	append(&response.body_storage, ..transmute([]u8)response_body)
	response.body = response.body_storage[:]
	return response, {}
}

@(test)
sheets_values_write_defaults_to_raw :: proc(t: ^testing.T) {
	peer := Sheets_Write_Peer{base = context.allocator}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	client := google.Client {
		credentials     = &credentials,
		execute         = sheets_write_http,
		cache_allocator = context.allocator,
	}
	defer google.client_clear(&client)
	_, token_error := google.access_token_store(
		&client,
		100,
		transmute([]u8)string(`{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}`),
	)
	testing.expect(t, token_error.kind == .None)
	row := [1]google.Cell{"=1+2"}
	updates := [1]google.Value_Update{{range = "Sheet1!A1", values = [][]google.Cell{row[:]}}}
	_, default_error := google.sheets_values_write(&client, "fixture", updates[:], 101)
	testing.expect(t, default_error.kind == .None)
	_, user_entered_error := google.sheets_values_write(&client, "fixture", updates[:], 102, .User_Entered)
	testing.expect(t, user_entered_error.kind == .None)
	testing.expect(t, peer.calls == 2)
	if peer.calls == 2 {
		default_body := string(peer.bodies[0][:peer.body_lens[0]])
		user_entered_body := string(peer.bodies[1][:peer.body_lens[1]])
		testing.expect(t, strings.contains(default_body, `"valueInputOption":"RAW"`))
		testing.expect(t, strings.contains(user_entered_body, `"valueInputOption":"USER_ENTERED"`))
		testing.expect(t, strings.contains(string(peer.urls[0][:peer.url_lens[0]]), "/values:batchUpdate"))
		testing.expect(t, strings.contains(string(peer.urls[1][:peer.url_lens[1]]), "/values:batchUpdate"))
	}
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
