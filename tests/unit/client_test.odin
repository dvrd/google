package unit

import google "shared:google"
import "core:encoding/json"
import "core:mem"
import "core:testing"
import "core:thread"
import "core:time"
import "shared:async"

@(test)
strict_json_rejects_ambiguous_and_unrepresentable_values :: proc(t: ^testing.T) {
	for input in ([]string {
			`{} {}`,
			`{} trailing`,
			`{"value":1,"value":2}`,
			`{"outer":{"value":1,"value":2}}`,
			`{"value":9223372036854775808}`,
			`{"value":1e9999}`,
			`{"value":NaN}`,
			`{"value":Infinity}`,
			`{"value":01}`,
			`{"value":1,}`,
			`{'value':1}`,
			`/*comment*/{}`,
			`{"value":[1,]}`,
			`{"value":`,
		}) {
		value, error := google.decode_json(transmute([]u8)input)
		testing.expect(t, error != .None, input)
		if error == .None {
			json.destroy_value(value)
		}
	}
}

@(test)
strict_json_preserves_types_and_full_document_ownership :: proc(t: ^testing.T) {
	value, error := google.decode_json(
		transmute([]u8)string(` {"integer":9223372036854775807,"float":1.5,"text":"\u00e9"} `),
	)

	if !testing.expect(t, error == .None, "strict valid JSON") {
		return
	}

	defer json.destroy_value(value)
	object, object_ok := value.(json.Object)

	if !testing.expect(t, object_ok) {
		return
	}

	integer, integer_ok := object["integer"].(json.Integer)
	testing.expect(t, integer_ok && integer == max(i64), "integer stays exact")
	floating, float_ok := object["float"].(json.Float)
	testing.expect(t, float_ok && floating == 1.5)
	text, text_ok := object["text"].(json.String)
	testing.expect(t, text_ok && text == "é")
}

@(test)
google_provider_hints_are_bounded_strict_and_do_not_classify_unrelated_fields :: proc(t: ^testing.T) {
	for item in ([]struct {
			body:     string,
			expected: google.Retry_Hint,
		} {
			{`{"error":{"message":"Quota exhausted"}}`, .Quota},
			{`{"error":{"message":"INTERNAL ERROR"}}`, .Transient},
			{`{"error":{"message":"timed out"}}`, .Transient},
			{`{"error":{"message":"permission denied"}}`, .None},
			{`{"details":"quota","error":{"message":"permission denied"}}`, .None},
			{`{"error":{"message":5}}`, .None},
			{`not-json`, .None},
			{`{"error":{"message":"quota"}} {}`, .None},
			{`{"error":{"message":"quota","message":"other"}}`, .None},
			{`{"error":{"message":"quota",}}`, .None},
		}) {
		testing.expect_value(t, google.retry_response_hint(transmute([]u8)item.body), item.expected)
	}

	large := make([]u8, google.MAX_ERROR_BODY_BYTES + 1)
	defer delete(large)
	testing.expect_value(t, google.retry_response_hint(large), .None)
	deep :: `{"error":{"message":"quota","value":[[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]]}}`
	testing.expect_value(t, google.retry_response_hint(transmute([]u8)string(deep)), .None)
}

@(test)
google_hint_allocation_failure_preserves_primary_error :: proc(t: ^testing.T) {
	previous := context.allocator
	context.allocator = mem.nil_allocator()
	client: google.Client
	error := google.quota_response_error(
		&client,
		.Service_Unavailable,
		transmute([]u8)string(`{"error":{"message":"quota"}}`),
		100,
		time.tick_now(),
	)
	context.allocator = previous
	testing.expect_value(t, error.kind, .API_Failed)
	testing.expect_value(t, error.status, .Service_Unavailable)
	testing.expect_value(t, error.retry_hint, .None)
}

@(test)
google_explicit_gate_is_monotonic_bounded_and_has_no_ambient_effect :: proc(t: ^testing.T) {
	gate: google.Quota_Gate

	for value in ([3]i64{0, -1, 86401}) {
		testing.expect_value(t, google.quota_gate_init(&gate, value).kind, .Invalid_Config)
	}

	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	testing.expect_value(t, google.quota_gate_init(&gate, 5).kind, .Invalid_Config)
	testing.expect_value(t, google.quota_gate_mark(&gate, 100).kind, .None)
	testing.expect_value(t, google.quota_gate_mark(&gate, 99).kind, .None)
	testing.expect(t, google.quota_gate_blocked(&gate, 189))
	testing.expect(t, !google.quota_gate_blocked(&gate, 190))
	client := google.Client {
		quota_gate = &gate,
	}

	testing.expect_value(t, google.quota_request_check(&client, google.SHEETS_URL, 100).kind, .Rate_Limited)
	testing.expect_value(t, google.quota_request_check(&client, google.DRIVE_FILES_URL, 100).kind, .None)
	client.quota_target = .All
	testing.expect_value(t, google.quota_request_check(&client, google.DRIVE_FILES_URL, 100).kind, .Rate_Limited)
	isolated: google.Client
	testing.expect_value(t, google.quota_request_check(&isolated, google.SHEETS_URL, 100).kind, .None)
	testing.expect_value(t, google.quota_gate_mark(&gate, max(i64) - 1).kind, .None)
	testing.expect_value(t, gate.until_s, max(i64))
}

Quota_Work :: struct {
	gate:   ^google.Quota_Gate,
	start:  i64,
	failed: bool,
}

quota_parallel_mark :: proc(data: rawptr) {
	work := cast(^Quota_Work)data

	for offset in i64(0) ..< 100 {
		if google.quota_gate_mark(work.gate, work.start + offset).kind != .None {
			work.failed = true
		}
	}
}

@(test)
google_shared_gate_synchronizes_concurrent_provider_observations :: proc(t: ^testing.T) {
	gate: google.Quota_Gate
	testing.expect_value(t, google.quota_gate_init(&gate, 90).kind, .None)
	work: [4]Quota_Work
	workers: [4]^thread.Thread

	for &entry, index in work {
		entry = {
			gate  = &gate,
			start = i64(index) * 100,
		}

		workers[index] = thread.create_and_start_with_data(&entry, quota_parallel_mark, context)

		if !testing.expect(t, workers[index] != nil) {
			for prior in 0 ..< index {
				thread.join(workers[prior])
				thread.destroy(workers[prior])
			}

			return
		}
	}

	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}

	for entry in work {
		testing.expect(t, !entry.failed)
	}

	testing.expect_value(t, gate.until_s, i64(489))
	testing.expect(t, google.quota_gate_blocked(&gate, 488))
	testing.expect(t, !google.quota_gate_blocked(&gate, 489))
}

@(test)
quota_client_gate_returns_the_shared_gate_and_tolerates_a_nil_client :: proc(t: ^testing.T) {
	gate: google.Quota_Gate
	client := google.Client {
		quota_gate = &gate,
	}
	other: google.Client
	testing.expect(t, google.quota_client_gate(&client) == &gate)
	testing.expect(t, google.quota_client_gate(&other) == nil)
	testing.expect(t, google.quota_client_gate(nil) == nil)
}

@(test)
status_error_names_the_statuses_callers_branch_on :: proc(t: ^testing.T) {
	cases := []struct {
		status: async.HTTP_Status,
		kind:   google.Error_Kind,
	} {{.Unauthorized, .Unauthorized}, {.Forbidden, .Forbidden}, {.Too_Many_Requests, .Rate_Limited}, {.Bad_Request, .API_Failed}, {.Not_Found, .API_Failed}, {.Internal_Server_Error, .API_Failed}, {.Service_Unavailable, .API_Failed}}
	for item in cases {
		error := google.status_error(item.status)
		testing.expect_value(t, error.kind, item.kind)
		testing.expect_value(t, error.status, item.status)
	}
}

@(test)
now_valid_leaves_room_for_a_day_long_token :: proc(t: ^testing.T) {
	testing.expect(t, google.now_valid(0))
	testing.expect(t, google.now_valid(1_800_000_000))
	testing.expect(t, google.now_valid(max(i64) - 86400))
	testing.expect(t, !google.now_valid(max(i64) - 86399))
	testing.expect(t, !google.now_valid(-1))
}

@(test)
bearer_valid_accepts_only_bounded_visible_ascii :: proc(t: ^testing.T) {
	testing.expect(t, google.bearer_valid("ya29.a0-_~+/=!"))

	longest := make([]u8, 8192)
	defer delete(longest)
	for &c in longest {
		c = 'a'
	}
	testing.expect(t, google.bearer_valid(string(longest)))
	too_long := make([]u8, 8193)
	defer delete(too_long)
	copy(too_long, longest)
	too_long[8192] = 'a'
	testing.expect(t, !google.bearer_valid(string(too_long)))

	for token in ([]string{"", "a b", "a\tb", "a\r\nb", "a\x7fb", "a\x00b", "tokén"}) {
		testing.expectf(t, !google.bearer_valid(token), "%q", token)
	}
}

@(test)
url_component_encodes_everything_but_unreserved_bytes :: proc(t: ^testing.T) {
	cases := []struct {
		text, encoded: string,
	} {
		{"", ""},
		{"AZaz09-_.~", "AZaz09-_.~"},
		{"a b+c", "a%20b%2Bc"},
		{"/?&=#%", "%2F%3F%26%3D%23%25"},
		{"é", "%C3%A9"},
		{"\x00\xff", "%00%FF"},
	}
	for item in cases {
		encoded := google.url_component(item.text)
		defer delete(encoded)
		testing.expect_value(t, encoded, item.encoded)
		testing.expect_value(t, google.url_component_size(item.text), len(item.encoded))
	}
}

@(test)
retry_message_hint_classifies_case_insensitive_markers :: proc(t: ^testing.T) {
	cases := []struct {
		message: string,
		hint:    google.Retry_Hint,
	} {
		{"Quota exceeded for quota metric", .Quota},
		{"RESOURCE_EXHAUSTED", .Quota},
		{"Internal Error", .Transient},
		{"Backend Error", .Transient},
		{"The service is currently unavailable.", .Transient},
		{"User Rate Limit Exceeded", .Transient},
		{"Request TIMED OUT", .Transient},
		{"The caller does not have permission", .None},
		{"", .None},
		// Quota wins over a transient marker in the same message.
		{"rate limit: quota exhausted", .Quota},
	}
	for item in cases {
		testing.expectf(t, google.retry_message_hint(item.message) == item.hint, "%q", item.message)
	}

	oversized := make([]u8, google.MAX_ERROR_BODY_BYTES + 1)
	defer delete(oversized)
	copy(oversized, "quota")
	testing.expect_value(t, google.retry_message_hint(string(oversized)), google.Retry_Hint.None)
}
