package tests

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

Drive_Fields_Peer :: struct {
	base:   mem.Allocator,
	status: int,
	body:   string,
	calls:  int,
	url:    [512]u8,
	url_n:  int,
}

drive_fields_http :: proc(
	request: http.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Drive_Fields_Peer)context.user_ptr
	peer.calls += 1
	peer.url_n = copy(peer.url[:], request.url)
	response := surf.Response{status = peer.status, allocator = peer.base}
	response.body_storage = make([dynamic]u8, 0, len(peer.body), peer.base)
	append(&response.body_storage, ..transmute([]u8)peer.body)
	response.body = response.body_storage[:]
	return response, {}
}

drive_fields_peer_url :: proc(peer: ^Drive_Fields_Peer) -> string {
	return string(peer.url[:peer.url_n])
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

Request_Observer_Record :: struct {
	calls, failures: int,
}

// Other tests may send requests concurrently: only requests made with the
// observing test's peer in context are counted, on that test's thread.
request_observer_mutex: sync.Mutex
request_observer_peer: rawptr
request_observer_record: Request_Observer_Record

request_observer_test_observe :: proc(started: time.Tick, ok: bool) {
	if context.user_ptr != sync.atomic_load(&request_observer_peer) {
		return
	}

	assert(time.tick_since(started) >= 0)
	request_observer_record.calls += 1
	if !ok {
		request_observer_record.failures += 1
	}
}

@(test)
request_observer_reports_each_authenticated_request_outcome :: proc(t: ^testing.T) {
	sync.mutex_lock(&request_observer_mutex)
	defer sync.mutex_unlock(&request_observer_mutex)
	request_observer_record = {}
	google.request_observer_set(request_observer_test_observe)
	defer google.request_observer_set(nil)

	peer := Drive_Fields_Peer{base = context.allocator, status = 200, body = "text"}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	sync.atomic_store(&request_observer_peer, rawptr(&peer))
	defer sync.atomic_store(&request_observer_peer, nil)
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = drive_fields_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	response, error := google.drive_file_export(&client, "file-1", "text/plain", 1000)
	surf.response_destroy(&response)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, request_observer_record, Request_Observer_Record{calls = 1})

	peer.status = 500
	response, error = google.drive_file_export(&client, "file-1", "text/plain", 1000)
	surf.response_destroy(&response)
	testing.expect(t, error.kind != .None)
	testing.expect_value(
		t,
		request_observer_record,
		Request_Observer_Record{calls = 2, failures = 1},
	)

	_, error = google.drive_file_export(&client, "file-1", "", 1000)
	testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, request_observer_record.calls, 2)
}
