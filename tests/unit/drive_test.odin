package unit

import google "shared:google"
import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
drive_operation_query_retains_literal_braces_and_escaped_markers :: proc(t: ^testing.T) {
	cases := []struct {
		key, expected: string,
	} {
		{"op-123", "trashed = false and appProperties has { key='botOperation' and value='op-123' }"},
		{
			"invoice's\\marker",
			"trashed = false and appProperties has { key='botOperation' and " + "value='invoice\\'s\\\\marker' }",
		},
		{
			"braces{percent%}",
			"trashed = false and appProperties has { key='botOperation' and " + "value='braces{percent%}' }",
		},
	}

	for item in cases {
		query := google.drive_operation_query(item.key)
		defer delete(query)
		testing.expect_value(t, query, item.expected)
	}
}

@(test)
google_listing_rejects_incomplete_repeated_and_oversized_pages :: proc(t: ^testing.T) {
	for body in ([]string {
			`{}`,
			`{"files":{}}`,
			`{"files":[],"incompleteSearch":true}`,
			`{"files":[],"incompleteSearch":"false"}`,
			`{"files":[],"nextPageToken":17}`,
			`{"files":[],"nextPageToken":"same"}`,
		}) {
		value, decode_error := google.decode_json(transmute([]u8)body)
		if !testing.expect_value(t, decode_error, .None) {
			return
		}
		document := google.Document {
			value     = value,
			allocator = context.allocator,
		}
		error := google.drive_files_page_validate(&document, "same")
		google.document_destroy(&document)
		testing.expect_value(t, error.kind, .Invalid_Response)
	}

	values := make(json.Array, google.DRIVE_PAGE_FILES_MAX + 1)
	object := make(json.Object)
	object[strings.clone("files")] = values
	document := google.Document {
		value = object,
	}

	defer json.destroy_value(document.value.(json.Object))
	testing.expect_value(t, google.drive_files_page_validate(&document, "").kind, .Limit_Exceeded)
}

@(test)
drive_query_literal_quotes_and_escapes :: proc(t: ^testing.T) {
	cases := []struct {
		value, literal: string,
	} {{"", "''"}, {"plain", "'plain'"}, {"it's", `'it\'s'`}, {`a\b`, `'a\\b'`}, {`\'`, `'\\\''`}, {"é \"x\"", "'é \"x\"'"}}
	for item in cases {
		literal := google.drive_query_literal(item.value)
		defer delete(literal)
		testing.expect_value(t, literal, item.literal)
	}
}

@(test)
drive_field_and_export_type_validators_are_bounded_allowlists :: proc(t: ^testing.T) {
	testing.expect(t, google.drive_file_fields_valid("id,name,mimeType"))
	testing.expect(t, google.drive_file_fields_valid("app_properties"))
	for fields in ([]string{"", "files(id)", "id name", "id/name", "*", "id,name\n"}) {
		testing.expectf(t, !google.drive_file_fields_valid(fields), "%q", fields)
	}
	longest := strings.repeat("a", google.DRIVE_FILE_FIELDS_BYTES_MAX)
	defer delete(longest)
	testing.expect(t, google.drive_file_fields_valid(longest))
	too_long := strings.repeat("a", google.DRIVE_FILE_FIELDS_BYTES_MAX + 1)
	defer delete(too_long)
	testing.expect(t, !google.drive_file_fields_valid(too_long))

	for mime in ([]string{"application/pdf", "text/csv", "application/vnd.oasis.opendocument.text", "image/svg-xml"}) {
		testing.expectf(t, google.drive_export_mime_valid(mime), "%q", mime)
	}
	for mime in ([]string{"", "Application/PDF", "text/csv; charset=utf-8", "application/x+zip", "text/*", "a%2Fb"}) {
		testing.expectf(t, !google.drive_export_mime_valid(mime), "%q", mime)
	}
	long_mime := strings.repeat("a", google.DRIVE_EXPORT_MIME_BYTES_MAX + 1)
	defer delete(long_mime)
	testing.expect(t, !google.drive_export_mime_valid(long_mime))
}

@(test)
drive_list_url_encodes_the_query_and_token :: proc(t: ^testing.T) {
	url, error := google.drive_list_url("name = 'a b'", "t+/=", "&pageSize=10")
	defer delete(url)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(
		t,
		string(url),
		google.DRIVE_FILES_URL + "?q=name%20%3D%20%27a%20b%27&pageToken=t%2B%2F%3D&pageSize=10",
	)

	default_url, default_error := google.drive_list_url("", "")
	defer delete(default_url)
	testing.expect_value(t, default_error.kind, google.Error_Kind.None)
	testing.expect_value(t, string(default_url), google.DRIVE_FILES_URL + "?q=&pageToken=" + google.DRIVE_LIST_DEFAULT_SUFFIX)

	long_token := strings.repeat("t", google.DRIVE_PAGE_TOKEN_BYTES_MAX + 1)
	defer delete(long_token)
	_, token_error := google.drive_list_url("", long_token)
	testing.expect_value(t, token_error.kind, google.Error_Kind.Invalid_Request)

	long_suffix := strings.repeat("s", google.DRIVE_LIST_SUFFIX_BYTES_MAX + 1)
	defer delete(long_suffix)
	_, suffix_error := google.drive_list_url("", "", long_suffix)
	testing.expect_value(t, suffix_error.kind, google.Error_Kind.Invalid_Request)
}

@(test)
drive_permission_url_lists_or_creates_for_a_valid_file :: proc(t: ^testing.T) {
	list, list_error := google.drive_permission_url("file_1", "next page", false)
	defer delete(list)
	testing.expect_value(t, list_error.kind, google.Error_Kind.None)
	testing.expect_value(
		t,
		string(list),
		google.DRIVE_FILES_URL +
		"/file_1/permissions?pageSize=100&supportsAllDrives=true&" +
		"fields=nextPageToken,permissions(id,type,role,deleted)&pageToken=next%20page",
	)

	create, create_error := google.drive_permission_url("file_1", "", true)
	defer delete(create)
	testing.expect_value(t, create_error.kind, google.Error_Kind.None)
	testing.expect_value(t, string(create), google.DRIVE_FILES_URL + "/file_1/permissions?supportsAllDrives=true&fields=id,type,role")

	for file_id in ([]string{"", "../file", "a/b", "id?x=1"}) {
		_, error := google.drive_permission_url(file_id, "", false)
		testing.expectf(t, error.kind == .Invalid_Request, "%q", file_id)
	}
}
