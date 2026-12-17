package integration

import "shared:async"
import "shared:surf"
import "core:io"
import "core:mem"
import "core:strings"
import "core:testing"

// A transport that failed without saying how.
IO_FAILURE :: surf.Error(io.Error.Unknown)

Fixture :: struct {
	t:        ^testing.T,
	calls:    int,
	response: string,
	status:   async.HTTP_Status,
}

fake_http :: proc(
	request: surf.Request,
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

Drive_Fields_Peer :: struct {
	base:   mem.Allocator,
	status: async.HTTP_Status,
	body:   string,
	calls:  int,
	url:    [512]u8,
	url_n:  int,
}

drive_fields_http :: proc(
	request: surf.Request,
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

files_body :: proc(count: int, element: string) -> string {
	builder: strings.Builder
	strings.write_string(&builder, `{"files":[`)

	for index in 0 ..< count {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}

		strings.write_string(&builder, element)
	}

	strings.write_string(&builder, `]}`)

	return strings.to_string(builder)
}
