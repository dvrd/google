package main

import google "shared:google"
import "shared:async"
import "shared:surf"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

// Deterministic API faults, not actual provider denial/quota/expiry evidence.
Google_Fault :: struct {
	t:                             ^testing.T,
	status:                async.HTTP_Status,
	tokens, reads, writes: int,
}
google_fault_execute :: proc(
	request: surf.Request,
	_: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Probe_Context)context.user_ptr
	fault := cast(^Google_Fault)peer.data
	if request.url == google.TOKEN_URL {
		fault.tokens += 1
		return fixture_response(
			`{"access_token":"private-fixture-token",` + `"token_type":"Bearer","expires_in":3600}`,
			allocator,
		)
	}
	if request.method == .GET {
		fault.reads += 1
	} else {
		fault.writes += 1
	}
	testing.expect_value(fault.t, request.method, .GET)
	testing.expect(fault.t, strings.contains(request.url, "/drive/v3/files/fixture_folder?"))
	response, error := fixture_response(
		`{"error":{"message":"private-provider-message",` + `"errors":[{"reason":"rateLimitExceeded"}]}}`,
		allocator,
	)
	response.status = fault.status
	return response, error
}

google_fault_probe :: proc(fault: ^Google_Fault, action: Action) -> Result {
	credentials: google.Credentials
	configured := google.credentials_refresh_token(&credentials, "fixture", "fixture", "fixture")
	assert(configured.kind == .None)
	defer google.credentials_clear(&credentials)
	peer := Probe_Context {
		scope    = TEST_SCOPE,
		action   = action,
		data     = fault,
		execute  = google_fault_execute,
		deadline = time.tick_add(time.tick_now(), time.Second),
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = guarded_execute,
		cache_allocator = context.allocator,
	}

	defer google.client_clear(&client)
	result := probe(&client, TEST_SCOPE, action, TEST_RUN, 1700000000)

	if fault.status == .Unauthorized {
		testing.expect_value(fault.t, client.access_token, "")
	}

	return result
}

@(test)
google_qualification_faults_stop_before_mutation_without_hidden_retry_or_raw_errors :: proc(t: ^testing.T) {
	for fixture in ([]struct {
			status: async.HTTP_Status,
			kind:   google.Error_Kind,
		}{{.Unauthorized, .Unauthorized}, {.Forbidden, .Forbidden}, {.Too_Many_Requests, .Rate_Limited}, {.Service_Unavailable, .API_Failed}}) {
		for action in ([]Action{.Read, .Write, .Cleanup}) {
			fault := Google_Fault {
				t      = t,
				status = fixture.status,
			}

			result := google_fault_probe(&fault, action)
			testing.expect(t, !result.ok && result.reason == .Provider_Error)
			testing.expect_value(t, result.provider_kind, fixture.kind)
			testing.expect_value(t, result.provider_status, int(fixture.status))
			testing.expect_value(t, result.cells, .Unverified)
			testing.expect_value(t, fault.tokens, 1)
			testing.expect_value(t, fault.reads, 1)
			testing.expect_value(t, fault.writes, 0)
			encoded, error := json.marshal(result, {use_enum_names = true})
			assert(error == nil)
			defer delete(encoded)
			testing.expect(t, !strings.contains(string(encoded), "private-"))
		}
	}
}
