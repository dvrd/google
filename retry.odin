package google

import "core:encoding/json"
import "core:strings"

Retry_Hint :: enum {None, Transient, Quota}
MAX_ERROR_BODY_BYTES :: 65536
MAX_ERROR_JSON_DEPTH :: 16

// Hints classify provider evidence; callers decide whether an operation is safe
// to retry. A hint never authorizes replay of an ambiguous mutation.
retry_message_hint :: proc(message: string) -> Retry_Hint {
	if len(message) > MAX_ERROR_BODY_BYTES {return .None}
	lower: [MAX_ERROR_BODY_BYTES]u8
	for byte, index in transmute([]u8)message {
		lower[index] = byte
		if byte >= 'A' && byte <= 'Z' {lower[index] += 'a'-'A'}
	}
	text := string(lower[:len(message)])
	if strings.contains(text, "exhausted") || strings.contains(text, "quota") {return .Quota}
	for marker in ([]string{"internal error", "backend error", "currently unavailable",
		"rate limit", "timeout", "timedout", "time out", "timed out"}) {
		if strings.contains(text, marker) {return .Transient}
	}
	return .None
}

quota_error_depth_valid :: proc(body: []u8) -> bool {
	if len(body) == 0 || len(body) > MAX_ERROR_BODY_BYTES {return false}
	tokens := json.make_tokenizer(string(body), .JSON, true)
	depth := 0
	for _ in 0..=len(body) {
		token, error := json.get_token(&tokens)
		if token.kind == .EOF {return depth == 0 && (error == .None || error == .EOF)}
		if error != .None {return false}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		if depth < 0 || depth > MAX_ERROR_JSON_DEPTH {return false}
	}
	return false
}

retry_response_hint :: proc(body: []u8) -> Retry_Hint {
	if !quota_error_depth_valid(body) {return .None}
	value, error := decode_json(body)
	defer json.destroy_value(value)
	if error != .None {return .None}
	object, valid := value.(json.Object)
	if !valid {return .None}
	detail, valid_detail := object["error"].(json.Object)
	if !valid_detail {return .None}
	message, valid_message := detail["message"].(json.String)
	if !valid_message {return .None}
	return retry_message_hint(string(message))
}

quota_response :: proc(body: []u8) -> bool {
	return retry_response_hint(body) == .Quota
}
