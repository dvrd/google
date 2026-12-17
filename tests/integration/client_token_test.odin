package integration

import google "shared:google"
import "shared:async"
import "shared:surf"
import "core:crypto"
import "core:crypto/rsa"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/pem"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

TOKEN_LIFETIME :: i64(3600)

TOKEN_SKEW :: i64(60)

@(test)
authorization_is_counted_against_the_header_cap :: proc(t: ^testing.T) {
	fixture := Fixture {
		t        = t,
		response = `{}`,
		status   = .OK,
	}

	previous := context.user_ptr
	context.user_ptr = &fixture
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = fake_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	defer google.client_clear(&client)

	for count in ([3]int{0, 122, 123}) {
		headers := make([]surf.Header, count)
		names := make([dynamic]string)

		for index in 0 ..< count {
			name := fmt.aprintf("H%d", index)
			append(&names, name)
			headers[index] = {name, "v"}
		}

		fixture.calls = 0
		response, error := google.authenticated_request(
			&client,
			{method = .GET, url = google.SHEETS_URL + "fixture", headers = headers},
			1000,
		)
		surf.response_destroy(&response)
		if count == 123 {
			testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Request)
			testing.expect_value(t, fixture.calls, 0)
		} else {
			testing.expect_value(t, error.kind, google.Error_Kind.None)
			testing.expect_value(t, fixture.calls, 1)
		}

		delete(headers)

		for name in names {
			delete(name)
		}

		delete(names)
	}

	authorization := make([]surf.Header, 1)
	authorization[0] = {"authorization", "v"}
	fixture.calls = 0
	response, error := google.authenticated_request(
		&client,
		{method = .GET, url = google.SHEETS_URL + "fixture", headers = authorization},
		1000,
	)
	surf.response_destroy(&response)
	testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Request)
	testing.expect_value(t, fixture.calls, 0)
	delete(authorization)
}

CACHED_BODY :: `{"access_token":"cached-token","token_type":"Bearer","expires_in":3600}`

FRESH_BODY :: `{"access_token":"fresh-token","token_type":"Bearer","expires_in":3600}`

OTHER_BODY :: `{"access_token":"other-token","token_type":"Bearer","expires_in":3600}`

NEWER_BODY :: `{"access_token":"newer-token","token_type":"Bearer","expires_in":3600}`

Token_Clock :: struct {
	now: i64,
}

token_clock_advance :: proc(clock: ^Token_Clock, seconds: i64) {
	clock.now += seconds
}

Token_Exchange :: enum {
	Refresh,
	Refresh_Fields,
	Service_Account,
	Cancel,
	Reject,
	Malformed,
}

Token_Provider :: struct {
	t:                        ^testing.T,
	refresh_calls, api_calls: int,
	exchange:                 Token_Exchange,
	refresh_status:           async.HTTP_Status,
	refresh_body:             string,
	token_request_body:       string,
	api_status:               async.HTTP_Status,
	api_body:                 string,
	api_transport:            surf.HTTP_Error,
	authorizations:           [8]string,
	authorization_count:      int,
}

token_provider :: proc(
	request: surf.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Token_Provider)context.user_ptr
	testing.expect(
		peer.t,
		config.max_redirects == 0 && !config.allow_http,
		"credentials cannot follow redirects or use HTTP",
	)
	testing.expect(peer.t, strings.has_prefix(request.url, "https://"), request.url)
	if request.url == google.TOKEN_URL {
		peer.refresh_calls += 1
		testing.expect_value(peer.t, request.method, .POST)
		if peer.exchange == .Service_Account {
			body := string(request.body)
			testing.expect(
				peer.t,
				strings.has_prefix(
					body,
					"grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=",
				),
			)
			token_request_body_capture(peer, body)
		} else {
			body := string(request.body)
			testing.expect(peer.t, strings.contains(body, "grant_type=refresh_token"))
			if peer.exchange == .Refresh_Fields {
				token_request_body_capture(peer, body)
			}
		}

		for header in request.headers {
			testing.expect(peer.t, header.name != "Authorization", "refresh does not send a bearer")
		}

		switch peer.exchange {
		case .Refresh:
			return token_provider_response(allocator, .OK, peer.refresh_body)
		case .Refresh_Fields:
			return token_provider_response(allocator, .OK, peer.refresh_body)
		case .Service_Account:
			return token_provider_response(allocator, .OK, peer.refresh_body)
		case .Cancel:
			return {}, {
				cause = async.Error(net.Connection_Error.Cancelled),
				phase = .Cancellation,
				write_effect = .Not_Sent,
			}
		case .Reject:
			return token_provider_response(allocator, peer.refresh_status, `{"error":"invalid_grant"}`)
		case .Malformed:
			return token_provider_response(
				allocator,
				.OK,
				`{"access_token":"x","token_type":"Bearer","expires_in":3600} {}`,
			)
		}
	}

	peer.api_calls += 1
	for header in request.headers {
		if header.name != "Authorization" {
			continue
		}

		if peer.authorization_count >= len(peer.authorizations) {
			testing.expect(peer.t, false, "authorization capture bound")
			return {}, {cause = async.Error(async.General_Error.Invalid_Config)}
		}

		owned, allocation_error := strings.clone(header.value)

		if allocation_error != nil {
			testing.expect(peer.t, false, "authorization clone")
			return {}, {cause = async.Error(allocation_error)}
		}

		peer.authorizations[peer.authorization_count] = owned
		peer.authorization_count += 1
	}
	if peer.api_transport.cause != nil {
		return {}, peer.api_transport
	}
	return token_provider_response(allocator, peer.api_status, peer.api_body)
}

token_provider_response :: proc(
	allocator: mem.Allocator,
	status: async.HTTP_Status,
	body: string,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	response := surf.Response {
		status    = status,
		allocator = allocator,
	}
	response.body_storage = make([dynamic]u8, 0, len(body), allocator)
	append(&response.body_storage, ..transmute([]u8)body)
	response.body = response.body_storage[:]
	return response, {}
}

// The peer owns one captured body; the test that selects a capturing exchange
// releases it with token_request_body_delete.
token_request_body_capture :: proc(peer: ^Token_Provider, body: string) {
	token_request_body_delete(peer)
	owned, allocation_error := strings.clone(body)
	if allocation_error != nil {
		testing.expect(peer.t, false, "token request body clone")
		return
	}
	peer.token_request_body = owned
}

token_request_body_delete :: proc(peer: ^Token_Provider) {
	crypto.zero_explicit(raw_data(peer.token_request_body), len(peer.token_request_body))
	delete(peer.token_request_body)
	peer.token_request_body = ""
}

token_form_decode :: proc(encoded: string) -> ([]u8, bool) {
	decoded := make([dynamic]u8, 0, len(encoded))
	for index := 0; index < len(encoded); index += 1 {
		if encoded[index] == '%' {
			if index + 2 >= len(encoded) {
				delete(decoded)
				return nil, false
			}
			high, high_ok := token_hex_value(encoded[index + 1])
			low, low_ok := token_hex_value(encoded[index + 2])
			if !high_ok || !low_ok {
				delete(decoded)
				return nil, false
			}
			append(&decoded, u8(high << 4 | low))
			index += 2
		} else if encoded[index] == '+' {
			append(&decoded, ' ')
		} else {
			append(&decoded, encoded[index])
		}
	}
	return decoded[:], true
}

token_hex_value :: proc(value: u8) -> (u8, bool) {
	switch {
	case value >= '0' && value <= '9':
		return value - '0', true
	case value >= 'A' && value <= 'F':
		return value - 'A' + 10, true
	case value >= 'a' && value <= 'f':
		return value - 'a' + 10, true
	}
	return 0, false
}

token_form_expect_field :: proc(t: ^testing.T, body, name, expected: string) {
	pairs := strings.split(body, "&")
	defer delete(pairs)
	found := false
	for pair in pairs {
		parts := strings.split(pair, "=")
		defer delete(parts)
		if len(parts) != 2 || parts[0] != name {
			continue
		}
		decoded, ok := token_form_decode(parts[1])
		if !testing.expect(t, ok, "token form field decodes") {
			return
		}
		defer delete(decoded)
		found = true
		testing.expect_value(t, string(decoded), expected)
	}
	testing.expect(t, found, "token form field is present")
}

token_bind :: proc(t: ^testing.T, credentials: ^google.Credentials, client: ^google.Client) -> bool {
	if !testing.expect_value(
		t,
		google.credentials_refresh_token(credentials, "client", "secret", "refresh").kind,
		.None,
	) {
		return false
	}

	client^ = {
		credentials     = credentials,
		execute         = token_provider,
		cache_allocator = context.allocator,
	}

	return true
}

token_seed :: proc(t: ^testing.T, client: ^google.Client, now: i64, body, cached: string) -> bool {
	stored, error := google.access_token_store(client, now, transmute([]u8)body)

	return testing.expect(
		t,
		error.kind == .None && stored == cached && raw_data(stored) == raw_data(client.access_token),
		"seed borrows the cache",
	)
}

token_release :: proc(client: ^google.Client, credentials: ^google.Credentials) {
	google.client_clear(client)
	google.credentials_clear(credentials)
}

token_authorizations_delete :: proc(peer: ^Token_Provider) {
	for index in 0 ..< peer.authorization_count {
		delete(peer.authorizations[index])
		peer.authorizations[index] = ""
	}

	peer.authorization_count = 0
}

@(test)
refresh_uses_surf_contract_and_cleans_owned_responses :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	fixture := Fixture {
		t        = t,
		response = `{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}`,
		status   = .OK,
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
google_serialized_simultaneous_expiry_refreshes_once_per_client :: proc(t: ^testing.T) {
	clock := Token_Clock {
		now = 1700000000,
	}

	peer := Token_Provider {
		t            = t,
		exchange     = .Refresh,
		refresh_body = FRESH_BODY,
		api_status   = .OK,
		api_body     = `{}`,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	defer token_authorizations_delete(&peer)

	if !token_bind(t, &credentials, &client) {
		return
	}

	if !token_seed(t, &client, clock.now, CACHED_BODY, "cached-token") {
		return
	}

	token_clock_advance(&clock, TOKEN_LIFETIME - TOKEN_SKEW - 1)
	hit, hit_error := google.access_token(&client, clock.now)
	testing.expect(
		t,
		hit_error.kind == .None && hit == "cached-token" && raw_data(hit) == raw_data(client.access_token),
		"inside the skew the borrow is the cache",
	)
	testing.expect_value(t, peer.refresh_calls, 0)

	token_clock_advance(&clock, 1)
	before, clone_error := strings.clone(client.access_token)

	if !testing.expect_value(t, clone_error, nil) {
		return
	}

	defer delete(before)
	refreshed, refresh_error := google.access_token(&client, clock.now)

	if !testing.expect_value(t, refresh_error.kind, .None) {
		return
	}

	testing.expect(
		t,
		refreshed == "fresh-token" && refreshed != before && raw_data(refreshed) == raw_data(client.access_token),
		"expiry publishes the new cache borrow",
	)
	testing.expect_value(t, client.expires_at, clock.now + TOKEN_LIFETIME)
	testing.expect_value(t, peer.refresh_calls, 1)
	testing.expect_value(t, peer.api_calls, 0)

	again, again_error := google.access_token(&client, clock.now)
	testing.expect(
		t,
		again_error.kind == .None && again == refreshed && raw_data(again) == raw_data(refreshed),
		"the same expired instant reuses the borrow",
	)
	testing.expect_value(t, peer.refresh_calls, 1)

	other_credentials: google.Credentials
	other: google.Client
	defer token_release(&other, &other_credentials)

	if !token_bind(t, &other_credentials, &other) {
		return
	}

	if !token_seed(t, &other, clock.now - (TOKEN_LIFETIME - TOKEN_SKEW), CACHED_BODY, "cached-token") {
		return
	}

	peer.refresh_body = OTHER_BODY
	other_token, other_error := google.access_token(&other, clock.now)

	if !testing.expect_value(t, other_error.kind, .None) {
		return
	}

	testing.expect(
		t,
		other_token == "other-token" && raw_data(other_token) != raw_data(again),
		"a second client does not share the refresh or the borrow",
	)
	testing.expect_value(t, peer.refresh_calls, 2)
	testing.expect(t, again == "fresh-token" && client.access_token == "fresh-token")
}

@(test)
google_cancelled_refresh_returns_no_borrow_and_parks_no_waiter :: proc(t: ^testing.T) {
	clock := Token_Clock {
		now = 1700000000,
	}

	peer := Token_Provider {
		t        = t,
		exchange = .Cancel,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	defer token_authorizations_delete(&peer)

	if !token_bind(t, &credentials, &client) {
		return
	}

	if !token_seed(t, &client, clock.now, CACHED_BODY, "cached-token") {
		return
	}

	token_clock_advance(&clock, TOKEN_LIFETIME - TOKEN_SKEW)
	kept := client.expires_at

	for attempt in 1 ..= 3 {
		cancelled, cancel_error := google.access_token(&client, clock.now)
		testing.expect(
			t,
			cancelled == "" && cancelled != client.access_token && client.access_token == "cached-token",
			"cancellation does not borrow the cached bearer",
		)
		testing.expect_value(t, cancel_error.kind, .HTTP_Failed)
		testing.expect_value(t, cancel_error.http.phase, .Cancellation)
		testing.expect_value(t, surf.error_cause(cancel_error.http), async.Error(net.Connection_Error.Cancelled))
		testing.expect_value(t, cancel_error.http.write_effect, .Not_Sent)
		testing.expect_value(t, cancel_error.retry_hint, .None)
		testing.expect_value(t, client.expires_at, kept)
		testing.expect_value(t, peer.refresh_calls, attempt)
		testing.expect_value(t, peer.api_calls, 0)
	}

	peer.exchange = .Refresh
	peer.refresh_body = FRESH_BODY
	refreshed, refresh_error := google.access_token(&client, clock.now)

	if !testing.expect_value(t, refresh_error.kind, .None) {
		return
	}

	testing.expect(t, refreshed == "fresh-token" && raw_data(refreshed) == raw_data(client.access_token))
	testing.expect_value(t, peer.refresh_calls, 4)
	followed, follow_error := google.access_token(&client, clock.now)
	testing.expect(t, follow_error.kind == .None && raw_data(followed) == raw_data(refreshed))
	testing.expect_value(t, peer.refresh_calls, 4)
}

@(test)
google_failed_refresh_keeps_the_cache_and_returns_no_borrow :: proc(t: ^testing.T) {
	clock := Token_Clock {
		now = 1700000000,
	}

	peer := Token_Provider {
		t              = t,
		exchange       = .Reject,
		refresh_status = .Unauthorized,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	defer token_authorizations_delete(&peer)

	if !token_bind(t, &credentials, &client) {
		return
	}

	if !token_seed(t, &client, clock.now, CACHED_BODY, "cached-token") {
		return
	}

	token_clock_advance(&clock, TOKEN_LIFETIME - TOKEN_SKEW)
	kept := client.expires_at

	rejected, reject_error := google.access_token(&client, clock.now)
	testing.expect(t, rejected == "" && client.access_token == "cached-token")
	testing.expect_value(t, reject_error.kind, .Unauthorized)
	testing.expect_value(t, reject_error.status, .Unauthorized)
	testing.expect_value(t, reject_error.retry_hint, .None)
	testing.expect_value(t, client.expires_at, kept)
	testing.expect_value(t, peer.refresh_calls, 1)
	repeated, repeat_error := google.access_token(&client, clock.now)
	testing.expect(
		t,
		repeated == "" && client.access_token == "cached-token" && client.expires_at == kept,
		"a token-endpoint 401 is not an API invalidation and is not shared",
	)
	testing.expect_value(t, repeat_error.kind, .Unauthorized)
	testing.expect_value(t, peer.refresh_calls, 2)

	peer.exchange = .Malformed
	malformed, malformed_error := google.access_token(&client, clock.now)
	testing.expect(t, malformed == "" && client.access_token == "cached-token")
	testing.expect_value(t, malformed_error.kind, .Invalid_Response)
	testing.expect_value(t, peer.refresh_calls, 3)
	testing.expect_value(t, peer.api_calls, 0)

	peer.exchange = .Refresh
	peer.refresh_body = FRESH_BODY
	refreshed, refresh_error := google.access_token(&client, clock.now)

	if !testing.expect_value(t, refresh_error.kind, .None) {
		return
	}

	testing.expect(
		t,
		refreshed == "fresh-token" &&
		refreshed != "cached-token" &&
		raw_data(refreshed) == raw_data(client.access_token),
	)
	testing.expect_value(t, peer.refresh_calls, 4)
}

@(test)
google_token_invalidation_drops_the_borrow_without_replaying_the_write :: proc(t: ^testing.T) {
	clock := Token_Clock {
		now = 1700000000,
	}

	peer := Token_Provider {
		t            = t,
		exchange     = .Refresh,
		refresh_body = FRESH_BODY,
		api_status   = .Unauthorized,
		api_body     = `{}`,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	defer token_authorizations_delete(&peer)

	if !token_bind(t, &credentials, &client) {
		return
	}

	if !token_seed(t, &client, clock.now, CACHED_BODY, "cached-token") {
		return
	}

	before, clone_error := strings.clone(client.access_token)

	if !testing.expect_value(t, clone_error, nil) {
		return
	}

	defer delete(before)

	google.client_token_clear(&client)
	testing.expect_value(t, client.access_token, "")
	cleared, clear_error := google.access_token(&client, clock.now)

	if !testing.expect_value(t, clear_error.kind, .None) {
		return
	}

	testing.expect(
		t,
		cleared == "fresh-token" && cleared != before && raw_data(cleared) == raw_data(client.access_token),
		"clear removes the borrow while the old window would still have hit",
	)
	testing.expect_value(t, peer.refresh_calls, 1)

	denied, denied_error := google.authenticated_request(
		&client,
		{method = .POST, url = google.DRIVE_FILES_URL},
		clock.now,
	)
	surf.response_destroy(&denied)
	testing.expect_value(t, denied_error.kind, .Unauthorized)
	testing.expect_value(t, denied_error.status, .Unauthorized)
	testing.expect_value(t, peer.api_calls, 1)
	testing.expect_value(t, peer.refresh_calls, 1)
	testing.expect_value(t, client.access_token, "")
	testing.expect_value(t, peer.authorization_count, 1)
	testing.expect_value(t, peer.authorizations[0], "Bearer fresh-token")

	peer.api_status = .OK
	peer.api_body = `{"files":[]}`
	peer.refresh_body = NEWER_BODY
	followed, follow_error := google.authenticated_request(
		&client,
		{method = .POST, url = google.DRIVE_FILES_URL},
		clock.now,
	)
	defer surf.response_destroy(&followed)

	if !testing.expect_value(t, follow_error.kind, .None) {
		return
	}

	testing.expect_value(t, peer.api_calls, 2)
	testing.expect_value(t, peer.refresh_calls, 2)
	testing.expect_value(t, peer.authorization_count, 2)
	testing.expect_value(t, peer.authorizations[1], "Bearer newer-token")
	testing.expect(t, client.access_token == "newer-token" && client.access_token != before)
}

@(test)
google_ambiguous_writes_stay_single_attempts_across_refresh :: proc(t: ^testing.T) {
	clock := Token_Clock {
		now = 1700000000,
	}

	peer := Token_Provider {
		t = t,
		exchange = .Refresh,
		refresh_body = FRESH_BODY,
		api_status = .OK,
		api_body = `{}`,
		api_transport = {
			cause = async.Error(net.Connection_Error.Cancelled),
			phase = .Cancellation,
			write_effect = .Not_Sent,
		},
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	defer token_authorizations_delete(&peer)

	if !token_bind(t, &credentials, &client) {
		return
	}

	if !token_seed(t, &client, clock.now, CACHED_BODY, "cached-token") {
		return
	}

	request := surf.Request {
		method = .POST,
		url    = google.DRIVE_FILES_URL,
	}

	cancelled, cancel_error := google.authenticated_request(&client, request, clock.now)
	surf.response_destroy(&cancelled)
	testing.expect_value(t, cancel_error.kind, .HTTP_Failed)
	testing.expect_value(t, cancel_error.http.phase, .Cancellation)
	testing.expect_value(t, cancel_error.http.write_effect, .Not_Sent)
	testing.expect_value(t, cancel_error.retry_hint, .None)
	testing.expect_value(t, peer.api_calls, 1)
	testing.expect_value(t, peer.refresh_calls, 0)
	testing.expect_value(t, client.access_token, "cached-token")

	peer.api_transport = {
		cause        = IO_FAILURE,
		phase        = .Write,
		write_effect = .Unknown,
	}

	ambiguous, ambiguous_error := google.authenticated_request(&client, request, clock.now)
	surf.response_destroy(&ambiguous)
	testing.expect_value(t, ambiguous_error.kind, .HTTP_Failed)
	testing.expect_value(t, ambiguous_error.http.write_effect, .Unknown)
	testing.expect_value(t, ambiguous_error.retry_hint, .None)
	testing.expect_value(t, peer.api_calls, 2)
	testing.expect_value(t, client.access_token, "cached-token")

	peer.api_transport = {}
	peer.api_status = .Internal_Server_Error
	peer.api_body = `{"error":{"message":"backend error"}}`
	transient, transient_error := google.authenticated_request(&client, request, clock.now)
	surf.response_destroy(&transient)
	testing.expect_value(t, transient_error.kind, .API_Failed)
	testing.expect_value(t, transient_error.status, .Internal_Server_Error)
	testing.expect_value(t, transient_error.retry_hint, .Transient)
	testing.expect_value(t, peer.api_calls, 3)
	testing.expect_value(t, peer.refresh_calls, 0)
	testing.expect_value(t, client.access_token, "cached-token")
	testing.expect_value(t, peer.authorization_count, 3)
	testing.expect_value(t, peer.authorizations[0], "Bearer cached-token")
	testing.expect_value(t, peer.authorizations[2], "Bearer cached-token")

	token_clock_advance(&clock, TOKEN_LIFETIME - TOKEN_SKEW)
	peer.exchange = .Cancel
	unsent, unsent_error := google.authenticated_request(&client, request, clock.now)
	surf.response_destroy(&unsent)
	testing.expect_value(t, unsent_error.kind, .HTTP_Failed)
	testing.expect_value(t, unsent_error.http.phase, .Cancellation)
	testing.expect_value(t, unsent_error.http.write_effect, .Not_Sent)
	testing.expect_value(t, peer.refresh_calls, 1)
	testing.expect_value(t, peer.api_calls, 3)
	testing.expect_value(t, peer.authorization_count, 3)
	testing.expect_value(t, client.access_token, "cached-token")

	peer.exchange = .Refresh
	peer.api_transport = {}
	refreshed_write, write_error := google.authenticated_request(&client, request, clock.now)
	surf.response_destroy(&refreshed_write)
	testing.expect_value(t, write_error.kind, .API_Failed)
	testing.expect_value(t, write_error.status, .Internal_Server_Error)
	testing.expect_value(t, write_error.retry_hint, .Transient)
	testing.expect_value(t, peer.refresh_calls, 2)
	testing.expect_value(t, peer.api_calls, 4)
	testing.expect_value(t, peer.authorization_count, 4)
	testing.expect_value(t, peer.authorizations[3], "Bearer fresh-token")
	testing.expect(
		t,
		client.access_token == "fresh-token" && raw_data(client.access_token) != nil,
		"a failed write keeps the new borrow and does not send it again",
	)
}

@(test)
unauthorized_writes_are_not_replayed_and_token_bodies_are_bounded :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect(t, google.credentials_refresh_token(&credentials, "client", "secret", "refresh").kind == .None)
	defer google.credentials_clear(&credentials)
	fixture := Fixture {
		t        = t,
		response = `{}`,
		status   = .Unauthorized,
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

@(test)
google_refresh_token_post_encodes_each_credential_field :: proc(t: ^testing.T) {
	peer := Token_Provider {
		t            = t,
		exchange     = .Refresh_Fields,
		refresh_body = FRESH_BODY,
	}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	defer token_request_body_delete(&peer)
	credentials: google.Credentials
	client: google.Client
	defer token_release(&client, &credentials)
	if !testing.expect_value(
		t,
		google.credentials_refresh_token(&credentials, "client-id", "secret/with space", "refresh+token").kind,
		.None,
	) {
		return
	}
	client = {
		credentials     = &credentials,
		execute         = token_provider,
		cache_allocator = context.allocator,
	}
	_, error := google.access_token(&client, 1700000000)
	if !testing.expect_value(t, error.kind, .None) {
		return
	}
	testing.expect_value(t, peer.refresh_calls, 1)
	testing.expect_value(t, peer.token_request_body, "grant_type=refresh_token&client_id=client-id&client_secret=secret%2Fwith%20space&refresh_token=refresh%2Btoken")
	token_form_expect_field(t, peer.token_request_body, "grant_type", "refresh_token")
	token_form_expect_field(t, peer.token_request_body, "client_id", "client-id")
	token_form_expect_field(t, peer.token_request_body, "client_secret", "secret/with space")
	token_form_expect_field(t, peer.token_request_body, "refresh_token", "refresh+token")
}

@(test)
google_service_account_token_post_signs_scoped_assertion :: proc(t: ^testing.T) {
	der := #load("../unit/testdata/import_rsa_openssl_2048.der")
	encoded, pem_error := pem.encode("PRIVATE KEY", der)
	if !testing.expect_value(t, pem_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(encoded), len(encoded))
		delete(encoded)
	}
	data, json_error := json.marshal(struct {
		type, client_email, private_key: string,
	}{"service_account", "fixture@example.test", string(encoded)})
	if !testing.expect_value(t, json_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	credentials: google.Credentials
	defer google.credentials_clear(&credentials)
	if !testing.expect_value(t, google.credentials_service_account(&credentials, data).kind, .None) {
		return
	}
	if !testing.expect_value(t, google.credentials_set_scope(&credentials, google.SHEETS_READONLY_SCOPE).kind, .None) {
		return
	}
	peer := Token_Provider {
		t            = t,
		exchange     = .Service_Account,
		refresh_body = FRESH_BODY,
	}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	defer token_request_body_delete(&peer)
	client := google.Client {
		credentials     = &credentials,
		execute         = token_provider,
		cache_allocator = context.allocator,
	}
	defer google.client_clear(&client)
	_, access_error := google.access_token(&client, 1700000000)
	if !testing.expect_value(t, access_error.kind, .None) {
		return
	}
	testing.expect_value(t, peer.refresh_calls, 1)
	prefix := "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion="
	if !testing.expect(t, strings.has_prefix(peer.token_request_body, prefix)) {
		return
	}
	assertion_bytes, form_ok := token_form_decode(peer.token_request_body[len(prefix):])
	if !testing.expect(t, form_ok, "JWT assertion form value decodes") {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(assertion_bytes), len(assertion_bytes))
		delete(assertion_bytes)
	}
	assertion := string(assertion_bytes)
	segments := strings.split(assertion, ".")
	defer delete(segments)
	if !testing.expect_value(t, len(segments), 3) {
		return
	}
	header_bytes, header_error := base64.decode(segments[0], base64.DEC_URL_TABLE, options = {.No_Padding})
	if !testing.expect_value(t, header_error, nil) {
		return
	}
	defer delete(header_bytes)
	header, header_parse_error := google.decode_json(header_bytes)
	if !testing.expect_value(t, header_parse_error, .None) {
		return
	}
	defer json.destroy_value(header)
	header_object, header_ok := header.(json.Object)
	if !testing.expect(t, header_ok) {
		return
	}
	algorithm, algorithm_ok := header_object["alg"].(json.String)
	testing.expect(t, algorithm_ok)
	testing.expect_value(t, string(algorithm), "RS256")
	payload_bytes, payload_error := base64.decode(segments[1], base64.DEC_URL_TABLE, options = {.No_Padding})
	if !testing.expect_value(t, payload_error, nil) {
		return
	}
	defer delete(payload_bytes)
	payload, payload_parse_error := google.decode_json(payload_bytes)
	if !testing.expect_value(t, payload_parse_error, .None) {
		return
	}
	defer json.destroy_value(payload)
	payload_object, payload_ok := payload.(json.Object)
	if !testing.expect(t, payload_ok) {
		return
	}
	scope, scope_ok := payload_object["scope"].(json.String)
	testing.expect(t, scope_ok)
	testing.expect_value(t, string(scope), google.SHEETS_READONLY_SCOPE)
	signature, signature_error := base64.decode(segments[2], base64.DEC_URL_TABLE, options = {.No_Padding})
	if !testing.expect_value(t, signature_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(signature), len(signature))
		delete(signature)
	}
	public_key: rsa.Public_Key
	defer rsa.public_key_clear(&public_key)
	rsa.public_key_set_priv(&public_key, &credentials.signing_key)
	unsigned := assertion[:len(segments[0]) + len(segments[1]) + 1]
	testing.expect(t, rsa.verify_pkcs1(&public_key, .SHA256, transmute([]u8)unsigned, signature), "JWT signature verifies with fixture key")
}
