package integration

import google "shared:google"
import "shared:surf"
import "core:sync"
import "core:testing"
import "core:time"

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

	peer := Drive_Fields_Peer{base = context.allocator, status = .OK, body = "text"}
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

	peer.status = .Internal_Server_Error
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
