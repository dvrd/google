package tests

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

Permission_Peer :: struct {
	base:   mem.Allocator,
	body:   string,
	calls:  int,
	status: int,
	mode:   int,
	valid:  bool,
}
permission_http :: proc(
	request: http.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Permission_Peer)context.user_ptr
	peer.calls += 1
	peer.valid &= strings.has_prefix(request.url, google.DRIVE_FILES_URL + "/file/permissions")
	body := peer.body
	if peer.mode == 1 {
		if peer.calls == 1 {
			body = `{"permissions":[],"nextPageToken":"next/+"}`
		} else {
			peer.valid &= strings.has_suffix(request.url, "pageToken=next%2F%2B")
			body = `{"permissions":[]}`
		}
	}
	if peer.mode == 2 {
		body = fmt.tprintf(`{{"permissions":[],"nextPageToken":"page-%d"}}`, peer.calls)
	}
	if request.method == .POST {
		peer.valid &= string(request.body) == `{"role":"reader","type":"anyone"}`
		content_types := 0

		for header in request.headers {
			if header.name == "Content-Type" && header.value == "application/json" {
				content_types += 1
			}
		}

		peer.valid &= content_types == 1
	}
	response := surf.Response {
		status    = peer.status,
		allocator = peer.base,
	}
	response.body_storage = make([dynamic]u8, 0, len(body), peer.base)
	append(&response.body_storage, ..transmute([]u8)body)
	response.body = response.body_storage[:]
	return response, {}
}

@(test)
google_permissions_require_bounded_valid_evidence :: proc(t: ^testing.T) {
	peer := Permission_Peer {
		base   = context.allocator,
		status = 200,
		valid  = true,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = permission_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	for fixture in ([]struct {
			body:           string,
			present, valid: bool,
		} {
			{`{"permissions":[]}`, false, true},
			{`{"permissions":[{"id":"x","type":"anyone","role":"reader"}]}`, true, true},
			{`{"permissions":[{"id":"x","type":"user","role":"reader"}]}`, false, true},
			{`{"permissions":[{"id":"x","type":"anyone","role":"reader","deleted":true}]}`, false, true},
			{`{}`, false, false},
			{`{"permissions":{}}`, false, false},
			{`{"permissions":[{}]}`, false, false},
			{`{"permissions":[],"nextPageToken":17}`, false, false},
			{`{"permissions":[{"id":"x","type":"anyone","role":"reader","deleted":"no"}]}`, false, false},
		}) {
		peer.body = fixture.body
		present, error := google.drive_public_reader_present(&client, "file", 1000)
		testing.expect_value(t, error.kind == .None, fixture.valid)
		testing.expect_value(t, present, fixture.present)
	}

	testing.expect(t, peer.valid)
}

@(test)
google_permission_mutation_is_one_post_and_pagination_is_finite :: proc(t: ^testing.T) {
	peer := Permission_Peer {
		base   = context.allocator,
		status = 403,
		body   = `{"error":{"message":"denied"}}`,
		valid  = true,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = permission_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	testing.expect_value(t, google.drive_public_reader_create(&client, "file", 1000).kind, .Forbidden)
	testing.expect_value(t, peer.calls, 1)
	peer.status, peer.body, peer.calls = 200, `{"permissions":[],"nextPageToken":"loop"}`, 0
	_, repeated := google.drive_public_reader_present(&client, "file", 1000)
	testing.expect_value(t, repeated.kind, .Invalid_Response)
	testing.expect_value(t, peer.calls, 2)
	peer.mode, peer.calls = 2, 0
	_, endless := google.drive_public_reader_present(&client, "file", 1000)
	testing.expect_value(t, endless.kind, .Invalid_Response)
	testing.expect_value(t, peer.calls, google.DRIVE_PERMISSION_PAGES_MAX)
	peer.mode, peer.calls = 1, 0
	present, valid := google.drive_public_reader_present(&client, "file", 1000)
	testing.expect_value(t, valid.kind, .None)
	testing.expect(t, !present && peer.valid)
	testing.expect_value(t, peer.calls, 2)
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
	testing.expect_value(t, google.drive_files_page_validate(&document, "").kind, .Invalid_Response)
}

Permission_Fault :: struct {
	base:                 mem.Allocator,
	fail_at, allocations: int,
}
permission_allocate :: proc(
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
	fault := cast(^Permission_Fault)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		fault.allocations += 1

		if fault.fail_at == fault.allocations {
			return nil, .Out_Of_Memory
		}
	}
	return fault.base.procedure(fault.base.data, mode, size, alignment, old, old_size, location)
}

permission_fault_case :: proc(t: ^testing.T, fail_at: int, paged := false) -> int {
	base := context.allocator
	fault := Permission_Fault {
		base    = base,
		fail_at = fail_at,
	}

	peer := Permission_Peer {
		base   = base,
		status = 200,
		valid  = true,
		body   = `{"permissions":[]}`,
	}

	if paged {
		peer.mode = 1
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	context.allocator = {
		procedure = permission_allocate,
		data      = &fault,
	}

	defer context.allocator = base
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = permission_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	present, error := google.drive_public_reader_present(&client, "file", 1000)

	if fail_at == 0 {
		testing.expect_value(t, error.kind, .None)
	} else {
		testing.expect_value(t, error.kind, .Allocation_Failed)
		testing.expect_value(t, error.http.allocation, .Out_Of_Memory)

		if peer.calls == 0 {
			testing.expect_value(t, error.http.write_effect, .Not_Sent)
		} else if !paged {
			testing.expect_value(t, error.http.write_effect, .Response_Received)
		} else {
			testing.expect(t, error.http.write_effect == .Not_Sent || error.http.write_effect == .Response_Received)
		}

		if error.http.write_effect == .Not_Sent {
			testing.expect_value(t, error.status, 0)
		} else {
			testing.expect_value(t, error.status, 200)
		}
	}

	testing.expect(t, !present && peer.valid)

	return fault.allocations
}

@(test)
google_permission_allocation_failures_clean_every_prefix_and_preserve_phase :: proc(t: ^testing.T) {
	points := permission_fault_case(t, 0)
	testing.expect(t, points >= 4)

	for failure in 1 ..= points {
		permission_fault_case(t, failure)
	}

	paged_points := permission_fault_case(t, 0, true)
	fmt.println("GOOGLE_PERMISSION_ALLOCATION_POINTS", points, paged_points)

	for failure in 1 ..= paged_points {
		permission_fault_case(t, failure, true)
	}
}

@(test)
google_permission_count_body_token_and_post_success_bounds_are_enforced :: proc(t: ^testing.T) {
	peer := Permission_Peer {
		base   = context.allocator,
		status = 200,
		valid  = true,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = permission_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}

	for count in ([2]int{100, 101}) {
		entries := strings.repeat(`{"id":"x","type":"user","role":"reader"},`, count)
		body := fmt.aprintf(`{{"permissions":[%s]}}`, entries[:len(entries) - 1])
		peer.body = body
		_, error := google.drive_public_reader_present(&client, "file", 1000)
		testing.expect_value(t, error.kind == .None, count == 100)
		delete(body)
		delete(entries)
	}

	large := strings.repeat(" ", google.DRIVE_PERMISSION_BODY_MAX + 1)
	peer.body = large
	_, body_error := google.drive_public_reader_present(&client, "file", 1000)
	testing.expect_value(t, body_error.kind, .Invalid_Response)
	delete(large)
	long_token := strings.repeat("x", google.DRIVE_PAGE_TOKEN_BYTES_MAX + 1)
	peer.body = fmt.aprintf(`{{"permissions":[],"nextPageToken":"%s"}}`, long_token)
	_, token_error := google.drive_public_reader_present(&client, "file", 1000)
	testing.expect_value(t, token_error.kind, .Invalid_Response)
	delete(peer.body)
	delete(long_token)
	peer.body = `{"id":"x","type":"anyone","role":"reader"}`
	testing.expect_value(t, google.drive_public_reader_create(&client, "file", 1000).kind, .None)
	oversized_query := strings.repeat("x", google.DRIVE_QUERY_BYTES_MAX + 1)
	before := peer.calls
	_, query_error := google.drive_files_list(&client, oversized_query, 1000)
	delete(oversized_query)
	testing.expect_value(t, query_error.kind, .Invalid_Request)
	testing.expect_value(t, peer.calls, before)
	testing.expect(t, peer.valid)
}
