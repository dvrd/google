package integration

import google "shared:google"
import "shared:async"
import "shared:surf"
import "core:mem"
import "core:testing"

Quota_Provider :: struct {
	calls:   int,
	status:  async.HTTP_Status,
	body:    string,
	failure: bool,
}

quota_provider :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Quota_Provider)context.user_ptr
	peer.calls += 1
	if peer.failure {
		return {}, {cause = IO_FAILURE, phase = .Read}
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
		status = .Forbidden,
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
	testing.expect_value(t, error.status, .Forbidden)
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
	testing.expect_value(t, failed.http.cause, IO_FAILURE)
	testing.expect_value(t, failed.retry_hint, .None)
	testing.expect_value(t, peer.calls, 2)
}

@(test)
google_shared_quota_observations_preserve_targeted_admission_policy :: proc(t: ^testing.T) {
	peer := Quota_Provider {
		status = .Forbidden,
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
	testing.expect_value(t, observed.status, .Forbidden)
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
