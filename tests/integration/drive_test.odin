package integration

import "../support"
import google "shared:google"
import surf "shared:surf"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

Drive_Mutation_Peer :: struct {
	base:    mem.Allocator,
	calls:   int,
	method:  [8]u8,
	method_n: int,
	url:     [512]u8,
	url_n:   int,
	body:    [2048]u8,
	body_n:  int,
}

drive_mutation_http :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Drive_Mutation_Peer)context.user_ptr
	peer.calls += 1
	#partial switch request.method {
	case .GET:
		peer.method_n = copy(peer.method[:], "GET")
	case .POST:
		peer.method_n = copy(peer.method[:], "POST")
	case .PATCH:
		peer.method_n = copy(peer.method[:], "PATCH")
	case:
		peer.method_n = copy(peer.method[:], "OTHER")
	}
	peer.url_n = copy(peer.url[:], request.url)
	peer.body_n = copy(peer.body[:], string(request.body))
	response_body := `{"id":"file-1"}`
	if request.method == .GET {
		response_body = "hello"
	}
	response := surf.Response{status = 200, allocator = peer.base}
	response.body_storage = make([dynamic]u8, 0, len(response_body), peer.base)
	append(&response.body_storage, ..transmute([]u8)response_body)
	response.body = response.body_storage[:]
	return response, {}
}

drive_mutation_peer_reset :: proc(peer: ^Drive_Mutation_Peer) {
	peer.calls = 0
	peer.method_n = 0
	peer.url_n = 0
	peer.body_n = 0
}

@(test)
drive_list_rejects_an_oversized_page_before_building_its_tree :: proc(t: ^testing.T) {
	base := context.allocator
	counter := support.Alloc_Count {
		base = base,
	}
	body := files_body(google.DRIVE_PAGE_FILES_MAX + 1, "{}")
	defer delete(body)
	fixture := Fixture {
		t        = t,
		response = body,
		status   = 200,
	}
	previous := context.user_ptr
	context.user_ptr = &fixture
	context.allocator = support.alloc_counter(&counter)
	defer {
		context.user_ptr = previous
		context.allocator = base
	}
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = fake_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	_, error := google.drive_files_list(&client, "trashed=false", 1000)
	testing.expect_value(t, error.kind, .Limit_Exceeded)
	testing.expect(t, counter.count < 40, "oversized page was parsed into a tree")
	context.allocator = base
	exact := files_body(google.DRIVE_PAGE_FILES_MAX, "{}")
	defer delete(exact)
	fixture.response = exact
	counter.count = 0
	document, exact_error := google.drive_files_list(&client, "trashed=false", 1000)

	if testing.expect_value(t, exact_error.kind, .None) {
		google.document_destroy(&document)
	}

	fixture.response = `{"files":[],"incompleteSearch":true}`
	_, incomplete := google.drive_files_list(&client, "trashed=false", 1000)
	testing.expect_value(t, incomplete.kind, .Invalid_Response)
}

Lookup_Peer :: struct {
	base:   mem.Allocator,
	calls:  int,
	mode:   int,
	paged:  bool,
	oversized: string,
}

lookup_http :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Lookup_Peer)context.user_ptr
	peer.calls += 1
	body := `{"files":[]}`

	if strings.contains(request.url, "/files/fixtureid?") {
		body = `{"id":"fixtureid"}`
	} else {
		switch peer.mode {
		case 1:
			body = `{"files":[{"id":"fixtureid"},{"id":"otherfile"}]}`
		case 2:
			if strings.contains(request.url, "pageToken=next") {
				peer.paged = true
				body = `{"files":[]}`
			} else {
				body = `{"files":[{"id":"fixtureid"}],"nextPageToken":"next"}`
			}
		case 3:
			token: [64]u8
			body = fmt.bprintf(
				token[:],
				"%s%d%s",
				`{"files":[],"nextPageToken":"page-`,
				peer.calls,
				`"}`,
			)
		case 4:
			if peer.oversized == "" {
				peer.oversized = files_body(google.DRIVE_PAGE_FILES_MAX + 1, `{"id":"fixtureid"}`)
			}

			body = peer.oversized
		}
	}

	response := surf.Response {
		status    = 200,
		allocator = allocator,
	}
	response.body_storage = make([dynamic]u8, 0, len(body), allocator)
	append(&response.body_storage, ..transmute([]u8)body)
	response.body = response.body_storage[:]

	return response, {}
}

@(test)
drive_operation_lookup_discards_pages_and_reports_its_limits :: proc(t: ^testing.T) {
	peer := Lookup_Peer {
		base = context.allocator,
	}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = lookup_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	_, found, missing := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, missing.kind, .None)
	testing.expect(t, !found)
	testing.expect_value(t, peer.calls, 1)
	peer.mode, peer.calls = 1, 0
	_, duplicated, duplicate_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, duplicate_error.kind, .Invalid_Response)
	testing.expect(t, !duplicated)
	testing.expect_value(t, peer.calls, 1)
	peer.mode, peer.calls = 2, 0
	document, located, located_error := google.drive_operation_lookup(&client, "op", 1000)

	if testing.expect(t, located && located_error.kind == .None && peer.calls == 3 && peer.paged) {
		google.document_destroy(&document)
	}

	peer.mode, peer.calls = 3, 0
	_, _, chain_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, chain_error.kind, .Limit_Exceeded)
	testing.expect_value(t, peer.calls, google.DRIVE_LOOKUP_PAGES_MAX)
	peer.mode, peer.calls = 4, 0
	_, _, sized_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, sized_error.kind, .Limit_Exceeded)
	testing.expect_value(t, peer.calls, 1)
	defer delete(peer.oversized)
	_, _, repeated := google.drive_operation_lookup(&client, "", 1000)
	testing.expect_value(t, repeated.kind, .Invalid_Request)
}

@(test)
drive_files_list_fields_selects_page_size_and_fields :: proc(t: ^testing.T) {
	peer := Drive_Fields_Peer{base = context.allocator, status = 200, body = `{"files":[]}`}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = drive_fields_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	document, error := google.drive_files_list_fields(&client, "q", "id,name,mimeType", 50, 1000)
	google.document_destroy(&document)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, peer.calls, 1)
	testing.expect(
		t,
		strings.has_suffix(
			drive_fields_peer_url(&peer),
			"&pageSize=50&supportsAllDrives=true&includeItemsFromAllDrives=true" +
			"&fields=nextPageToken,incompleteSearch,files(id,name,mimeType)",
		),
	)

	long_fields := strings.repeat("a", google.DRIVE_FILE_FIELDS_BYTES_MAX + 1)
	defer delete(long_fields)
	for item in ([]struct {
			fields: string,
			size:   int,
		} {
			{"id", 0},
			{"id", google.DRIVE_PAGE_FILES_MAX + 1},
			{"", 10},
			{"id,name)&x=(", 10},
			{"parents/id", 10},
			{long_fields, 10},
		}) {
		_, invalid := google.drive_files_list_fields(&client, "q", item.fields, item.size, 1000)
		testing.expect_value(t, invalid.kind, google.Error_Kind.Invalid_Request)
	}
	testing.expect_value(t, peer.calls, 1)
}

@(test)
drive_file_export_encodes_the_media_type_and_rejects_others :: proc(t: ^testing.T) {
	peer := Drive_Fields_Peer{base = context.allocator, status = 200, body = "%PDF"}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = drive_fields_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	response, error := google.drive_file_export(&client, "file-1", "application/pdf", 1000)
	defer surf.response_destroy(&response)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, string(response.body), "%PDF")
	testing.expect_value(
		t,
		drive_fields_peer_url(&peer),
		google.DRIVE_FILES_URL + "/file-1/export?mimeType=application%2Fpdf",
	)

	for mime in ([]string{"", "Application/pdf", "text/plain;charset=utf-8", "a b"}) {
		_, invalid := google.drive_file_export(&client, "file-1", mime, 1000)
		testing.expect_value(t, invalid.kind, google.Error_Kind.Invalid_Request)
	}
	_, invalid := google.drive_file_export(&client, "../file", "application/pdf", 1000)
	testing.expect_value(t, invalid.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, peer.calls, 1)
}

@(test)
drive_mutations_record_method_url_and_body :: proc(t: ^testing.T) {
	peer := Drive_Mutation_Peer{base = context.allocator}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = drive_mutation_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	created, create_error := google.drive_file_create(
		&client,
		google.Drive_Metadata{name = "ledger", mimeType = "application/pdf"},
		1000,
	)
	google.document_destroy(&created)
	testing.expect_value(t, create_error.kind, google.Error_Kind.None)
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "POST")
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "supportsAllDrives=true"))
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "fields=id,name,webViewLink,appProperties"))
	testing.expect(t, !strings.contains(string(peer.url[:peer.url_n]), "/upload/"))
	testing.expect(t, strings.contains(string(peer.body[:peer.body_n]), `"name":"ledger"`))

	drive_mutation_peer_reset(&peer)
	moved, move_error := google.drive_file_update(
		&client,
		"file-1",
		google.Drive_Metadata{},
		1000,
		"folder-a",
		"folder-b",
	)
	google.document_destroy(&moved)
	testing.expect_value(t, move_error.kind, google.Error_Kind.None)
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "PATCH")
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "addParents=folder-a"))
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "removeParents=folder-b"))
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "supportsAllDrives=true"))
	testing.expect(t, !strings.contains(string(peer.body[:peer.body_n]), "folder-a"))
	testing.expect(t, !strings.contains(string(peer.body[:peer.body_n]), "folder-b"))

	drive_mutation_peer_reset(&peer)
	trashed, trash_error := google.drive_file_trash(&client, "file-1", 1000)
	google.document_destroy(&trashed)
	testing.expect_value(t, trash_error.kind, google.Error_Kind.None)
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "PATCH")
	testing.expect_value(
		t,
		string(peer.url[:peer.url_n]),
		google.DRIVE_FILES_URL + "/file-1?supportsAllDrives=true&fields=id,trashed",
	)
	testing.expect_value(t, string(peer.body[:peer.body_n]), `{"trashed":true}`)

	drive_mutation_peer_reset(&peer)
	copied, copy_error := google.drive_file_copy(
		&client,
		"file-1",
		google.Drive_Metadata{name = "copy"},
		1000,
	)
	google.document_destroy(&copied)
	testing.expect_value(t, copy_error.kind, google.Error_Kind.None)
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "POST")
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "/file-1/copy?"))
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "supportsAllDrives=true"))
	testing.expect(t, strings.contains(string(peer.body[:peer.body_n]), `"name":"copy"`))

	drive_mutation_peer_reset(&peer)
	download, download_error := google.drive_file_download(&client, "file-1", 1000)
	defer surf.response_destroy(&download)
	testing.expect_value(t, download_error.kind, google.Error_Kind.None)
	testing.expect_value(t, string(download.body), "hello")
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "GET")
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "alt=media"))
	testing.expect(t, strings.contains(string(peer.url[:peer.url_n]), "supportsAllDrives=true"))
	testing.expect_value(t, peer.body_n, 0)

	drive_mutation_peer_reset(&peer)
	exported, export_error := google.drive_document_export_text(&client, "file-1", 1000)
	defer surf.response_destroy(&exported)
	testing.expect_value(t, export_error.kind, google.Error_Kind.None)
	testing.expect_value(t, string(exported.body), "hello")
	testing.expect_value(t, peer.calls, 1)
	testing.expect_value(t, string(peer.method[:peer.method_n]), "GET")
	testing.expect(
		t,
		strings.contains(string(peer.url[:peer.url_n]), "/export?mimeType=text%2Fplain"),
	)
	testing.expect_value(t, peer.body_n, 0)

	drive_mutation_peer_reset(&peer)
	_, invalid_create := google.drive_file_create(&client, google.Drive_Metadata{}, 1000)
	testing.expect_value(t, invalid_create.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, peer.calls, 0)
	_, invalid_move := google.drive_file_update(
		&client,
		"file-1",
		google.Drive_Metadata{parents = []string{"folder-a"}},
		1000,
	)
	testing.expect_value(t, invalid_move.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, peer.calls, 0)
	_, invalid_trash := google.drive_file_trash(&client, "../file", 1000)
	testing.expect_value(t, invalid_trash.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, peer.calls, 0)
}

Drive_Upload_Peer :: struct {
	base:   mem.Allocator,
	calls:  int,
	method: surf.Method,
	url:    [512]u8,
	url_n:  int,
	body:   [2048]u8,
	body_n: int,
}

drive_upload_http :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Drive_Upload_Peer)context.user_ptr
	peer.calls += 1
	peer.method = request.method
	peer.url_n = copy(peer.url[:], request.url)
	peer.body_n = copy(peer.body[:], string(request.body))
	response := surf.Response{status = 200, allocator = peer.base}
	response.body_storage = make([dynamic]u8, 0, len(`{"id":"file-1"}`), peer.base)
	append(&response.body_storage, ..transmute([]u8)string(`{"id":"file-1"}`))
	response.body = response.body_storage[:]
	return response, {}
}

@(test)
drive_upload_rejects_media_types_that_break_framing :: proc(t: ^testing.T) {
	peer := Drive_Upload_Peer{base = context.allocator}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = drive_upload_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	content := transmute([]u8)string("hello")
	metadata := google.Drive_Metadata{name = "ledger", mimeType = "application/pdf"}
	for mime in ([]string{"application/pdf", "image/svg+xml", ""}) {
		document, error := google.drive_file_upload(&client, metadata, content, 1000, mime)
		if testing.expect_value(t, error.kind, google.Error_Kind.None) {
			google.document_destroy(&document)
		}
		body := string(peer.body[:peer.body_n])
	url := string(peer.url[:peer.url_n])
		expected_mime := mime if mime != "" else metadata.mimeType
		testing.expect_value(t, peer.method, surf.Method.POST)
		testing.expect(t, strings.contains(url, "uploadType=multipart"))
		testing.expect(t, strings.has_prefix(url, "https://www.googleapis.com/upload/drive/v3/files?"))
		expected_header := fmt.aprintf("Content-Type: %s", expected_mime)
		testing.expect(t, strings.contains(body, expected_header))
		delete(expected_header)
		testing.expect_value(t, peer.calls, 1)
		peer.calls = 0
	}

	for bad_mime in ([]string{"text/plain\r\nX-Injected: 1", "application/x-bot_mesa_drive_multipart_boundary"}) {
		_, error := google.drive_file_upload(&client, metadata, content, 1000, bad_mime)
		testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Request)
		testing.expect_value(t, peer.calls, 0)
	}
	bad_metadata := google.Drive_Metadata{name = "ledger", mimeType = "text/plain\nX"}
	_, error := google.drive_file_upload(&client, bad_metadata, content, 1000)
	testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, peer.calls, 0)

	boundary_content := transmute([]u8)string("bot_mesa_drive_multipart_boundary")
	document, boundary_error := google.drive_file_upload(&client, metadata, boundary_content, 1000)
	if testing.expect_value(t, boundary_error.kind, google.Error_Kind.None) {
		google.document_destroy(&document)
	}
	boundary_body := string(peer.body[:peer.body_n])
	testing.expect_value(t, peer.calls, 1)
	testing.expect(t, strings.contains(boundary_body, "--bot_mesa_drive_multipart_boundary_"))
	testing.expect(t, !strings.contains(boundary_body, "--bot_mesa_drive_multipart_boundary--"))
}
