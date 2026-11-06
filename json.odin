package google

import "core:encoding/json"
import "core:strconv"
import "core:math"

// core:encoding/json validates a single value but does not require EOF. API
// responses, credential files and persisted records require exactly one JSON value.
decode_json :: proc(data: []u8) -> (json.Value, json.Error) {
	if !json.is_valid(data, .JSON, true) {
		return json.Null(nil), .Unexpected_Token
	}

	// The installed core parser discards strconv's success flags for numbers.
	// Validate numeric tokens before parsing, including nested values. Using
	// the same tokenizer keeps escaped strings and exponent syntax intact.
	tokens := json.make_tokenizer(cast(string)data, .JSON, true)
	previous: json.Token_Kind
	for {
		token, token_error := json.get_token(&tokens)
		if token.kind == .EOF &&
		   (token_error == .None || token_error == .EOF) {
			break
		}

		if token_error != .None {
			return json.Null(nil), token_error
		}

		// Core accepts a comma immediately before an object/array close even
		// in .JSON mode. API and credential documents require strict JSON.
		if previous == .Comma && (token.kind == .Close_Brace || token.kind == .Close_Bracket) {
			return json.Null(nil), .Unexpected_Token
		}
		previous = token.kind

		#partial switch token.kind {
		case .Integer:
			_, valid := strconv.parse_i64(token.text)
			if !valid {
				return json.Null(nil), .Invalid_Number
			}

		case .Float:
			value, valid := strconv.parse_f64(token.text)
			if !valid || math.is_inf(value) || math.is_nan(value) {
				return json.Null(nil), .Invalid_Number
			}

		case .Infinity, .NaN:
			return json.Null(nil), .Invalid_Number
		}
	}

	parser := json.make_parser(data, .JSON, true)
	value, err := json.parse_value(&parser)
	if err != .None {
		return value, err
	}

	if parser.curr_token.kind != .EOF {
		json.destroy_value(value)
		return json.Null(nil), .Unexpected_Token
	}

	return value, .None
}
