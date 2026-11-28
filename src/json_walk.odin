package google

import "base:intrinsics"
import "core:encoding/json"
import "core:math"
import "core:strconv"

// Strict JSON walker. It reads one value from a buffer and allocates only when
// a caller copies a scalar out. Sheets grids and Drive page limits use it so a
// response is not turned into a value tree before those limits apply.
JSON_WALK_DEPTH_MAX :: 16
JSON_WALK_KEYS_MAX :: 64

Json_Walk :: struct {
	tokens: json.Tokenizer,
	token:  json.Token,
	depth:  int,
}

Json_Key_Set :: struct {
	hash:     [JSON_WALK_KEYS_MAX]u64,
	count:    int,
	overflow: bool,
}

json_walk_open :: proc(data: []u8) -> (Json_Walk, Error) {
	walk := Json_Walk {
		tokens = json.make_tokenizer(string(data), .JSON, true),
	}
	error := json_walk_pull(&walk)

	if error.kind != .None {
		return {}, error
	}

	return walk, {}
}

json_walk_pull :: proc(walk: ^Json_Walk) -> Error {
	token, token_error := json.get_token(&walk.tokens)
	walk.token = token

	if token.kind == .EOF && (token_error == .None || token_error == .EOF) {
		return {}
	}

	if token_error != .None {
		return {kind = .Invalid_Response}
	}

	if !json_number_ok(token) {
		return {kind = .Invalid_Response}
	}

	return {}
}

json_walk_end :: proc(walk: ^Json_Walk) -> Error {
	if walk.token.kind != .EOF {
		return {kind = .Invalid_Response}
	}

	return {}
}

// Numbers are rejected when they are not an exact i64 or a finite f64.
json_number_ok :: proc(token: json.Token) -> bool {
	#partial switch token.kind {
	case .Integer:
		_, valid := strconv.parse_i64(token.text)
		return valid
	case .Float:
		value, valid := strconv.parse_f64(token.text)
		return valid && !math.is_inf(value) && !math.is_nan(value)
	}

	return true
}

// Copies an unescaped JSON string token into dst. dst == nil reports the
// unescaped length and writes nothing.
json_string_decode :: proc(quoted: string, dst: []u8) -> (n: int, ok: bool) {
	if len(quoted) < 2 || quoted[0] != '"' || quoted[len(quoted) - 1] != '"' {
		return 0, false
	}

	raw := quoted[1:len(quoted) - 1]
	escaped := false

	for c in transmute([]u8)raw {
		if c == '\\' {
			escaped = true
			break
		}
	}

	if !escaped {
		if dst != nil && len(dst) < len(raw) {
			return 0, false
		}

		if dst != nil {
			copy(dst, raw)
		}

		return len(raw), true
	}

	value, error := json.unquote_string(json.Token{kind = .String, text = quoted}, .JSON)

	if error != .None {
		return 0, false
	}

	defer delete(value)

	if dst != nil && len(dst) < len(value) {
		return 0, false
	}

	if dst != nil {
		copy(dst, value)
	}

	return len(value), true
}

json_walk_string :: proc(walk: ^Json_Walk, dst: []u8) -> (string, Error) {
	if walk.token.kind != .String {
		return "", {kind = .Invalid_Response}
	}

	n, ok := json_string_decode(walk.token.text, dst)

	if !ok {
		return "", {kind = .Invalid_Response}
	}

	value := ""

	if dst != nil {
		value = string(dst[:n])
	}

	if error := json_walk_pull(walk); error.kind != .None {
		return "", error
	}

	return value, {}
}

json_walk_skip :: proc(walk: ^Json_Walk) -> Error {
	#partial switch walk.token.kind {
	case .Null, .True, .False, .Integer, .Float, .String:
		return json_walk_pull(walk)
	case .Open_Bracket:
		return json_walk_skip_array(walk)
	case .Open_Brace:
		return json_walk_skip_object(walk)
	}

	return {kind = .Invalid_Response}
}

json_walk_skip_array :: proc(walk: ^Json_Walk) -> Error {
	if walk.depth >= JSON_WALK_DEPTH_MAX {
		return {kind = .Invalid_Response}
	}

	walk.depth += 1
	defer walk.depth -= 1

	if error := json_walk_pull(walk); error.kind != .None {
		return error
	}

	if walk.token.kind == .Close_Bracket {
		return json_walk_pull(walk)
	}

	for {
		if error := json_walk_skip(walk); error.kind != .None {
			return error
		}

		if walk.token.kind == .Close_Bracket {
			return json_walk_pull(walk)
		}

		if walk.token.kind != .Comma || json_walk_pull(walk).kind != .None || walk.token.kind == .Close_Bracket {
			return {kind = .Invalid_Response}
		}
	}
}

json_walk_skip_object :: proc(walk: ^Json_Walk) -> Error {
	return json_walk_object(walk, nil)
}

// on_key, when set, owns the current value token. It returns true when it
// consumed that value. A false result lets the walker skip the value.
Json_Key_Proc :: proc(walk: ^Json_Walk, key: string, user: rawptr) -> (consumed: bool, error: Error)

json_walk_object :: proc(walk: ^Json_Walk, on_key: Json_Key_Proc, user: rawptr = nil) -> Error {
	if walk.token.kind != .Open_Brace || walk.depth >= JSON_WALK_DEPTH_MAX {
		return {kind = .Invalid_Response}
	}

	walk.depth += 1
	defer walk.depth -= 1

	if error := json_walk_pull(walk); error.kind != .None {
		return error
	}

	if walk.token.kind == .Close_Brace {
		return json_walk_pull(walk)
	}

	keys: Json_Key_Set
	key_buf: [128]u8

	for {
		if walk.token.kind != .String {
			return {kind = .Invalid_Response}
		}

		quoted := walk.token.text
		n, decoded := json_string_decode(quoted, nil)

		if !decoded {
			return {kind = .Invalid_Response}
		}

		long := n > len(key_buf)
		key := quoted

		if !long {
			if _, ok := json_string_decode(quoted, key_buf[:]); !ok {
				return {kind = .Invalid_Response}
			}

			key = string(key_buf[:n])
		}

		if !json_key_add(&keys, key) {
			return {kind = .Invalid_Response}
		}

		if json_walk_pull(walk).kind != .None || walk.token.kind != .Colon || json_walk_pull(walk).kind != .None {
			return {kind = .Invalid_Response}
		}

		consumed := false

		if on_key != nil && !long {
			did, error := on_key(walk, key, user)

			if error.kind != .None {
				return error
			}

			consumed = did
		}

		if !consumed {
			if error := json_walk_skip(walk); error.kind != .None {
				return error
			}
		}

		if walk.token.kind == .Close_Brace {
			return json_walk_pull(walk)
		}

		if walk.token.kind != .Comma || json_walk_pull(walk).kind != .None || walk.token.kind == .Close_Brace {
			return {kind = .Invalid_Response}
		}
	}
}

json_key_add :: proc(keys: ^Json_Key_Set, key: string) -> bool {
	if keys.overflow {
		return true
	}

	if keys.count == len(keys.hash) {
		keys.overflow = true
		return true
	}

	hash := json_fnv(key)

	for seen in keys.hash[:keys.count] {
		if seen == hash {
			return false
		}
	}

	keys.hash[keys.count] = hash
	keys.count += 1

	return true
}

json_fnv :: proc(key: string) -> u64 {
	hash: u64 = 14695981039346656037

	for c in transmute([]u8)key {
		hash ~= u64(c)
		hash, _ = intrinsics.overflow_mul(hash, 1099511628211)
	}

	return hash
}
