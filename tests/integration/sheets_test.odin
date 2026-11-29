package integration

import google "shared:google"
import "core:testing"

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
