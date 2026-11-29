package unit

import google "shared:google"
import "core:encoding/json"
import "core:strings"
import "core:testing"

// Opens text, skips its one value and requires the end of input.
json_walk_whole :: proc(text: string) -> google.Error_Kind {
	walk, error := google.json_walk_open(transmute([]u8)text)
	if error.kind != .None {
		return error.kind
	}
	if error = google.json_walk_skip(&walk); error.kind != .None {
		return error.kind
	}
	return google.json_walk_end(&walk).kind
}

@(test)
json_walk_skips_every_well_formed_value :: proc(t: ^testing.T) {
	for text in ([]string {
			`null`,
			`true`,
			`false`,
			`-12`,
			`0.5e3`,
			`"text"`,
			`[]`,
			`{}`,
			`[1, "a", null, [true], {"k": [false]}]`,
			`{"a": 1, "b": {"c": [1, 2, {"d": "e"}]}, "f": ""}`,
			"  \n\t{\"a\" : 1}\n",
		}) {
		testing.expectf(t, json_walk_whole(text) == .None, "%q", text)
	}
}

@(test)
json_walk_rejects_malformed_and_unrepresentable_input :: proc(t: ^testing.T) {
	for text in ([]string {
			`[1,]`,
			`[,1]`,
			`[1 2]`,
			`{"a":1,}`,
			`{"a" 1}`,
			`{a:1}`,
			`{1:1}`,
			`{"a":1 "b":2}`,
			`[`,
			`{"a":`,
			`"open`,
			`9223372036854775808`,
			`-9223372036854775809`,
			`1e400`,
			`-1e400`,
			`{"a":1,"a":2}`,
			`{"a":1,"a":2}`,
			`[1] [2]`,
			`{} x`,
			`"bad \q"`,
			`{"a\q":1}`,
		}) {
		testing.expectf(t, json_walk_whole(text) == .Invalid_Response, "%q", text)
	}
}

@(test)
json_walk_limits_nesting_to_its_depth :: proc(t: ^testing.T) {
	depth := google.JSON_WALK_DEPTH_MAX
	open := strings.repeat("[", depth + 1)
	close := strings.repeat("]", depth + 1)
	defer delete(open)
	defer delete(close)
	deepest := strings.concatenate({open[:depth], close[:depth]})
	too_deep := strings.concatenate({open, close})
	defer delete(deepest)
	defer delete(too_deep)
	testing.expect_value(t, json_walk_whole(deepest), google.Error_Kind.None)
	testing.expect_value(t, json_walk_whole(too_deep), google.Error_Kind.Invalid_Response)

	objects := strings.builder_make()
	defer strings.builder_destroy(&objects)
	for _ in 0 ..< depth + 1 {
		strings.write_string(&objects, `{"a":`)
	}
	strings.write_string(&objects, "1")
	for _ in 0 ..< depth + 1 {
		strings.write_byte(&objects, '}')
	}
	testing.expect_value(t, json_walk_whole(strings.to_string(objects)), google.Error_Kind.Invalid_Response)
}

@(test)
json_walk_checks_duplicates_only_within_its_key_budget :: proc(t: ^testing.T) {
	object := strings.builder_make()
	defer strings.builder_destroy(&object)

	// The same key in sibling objects is not a duplicate.
	testing.expect_value(t, json_walk_whole(`[{"a":1},{"a":2}]`), google.Error_Kind.None)

	// Past JSON_WALK_KEYS_MAX keys an object is still walked, but its keys are no
	// longer recorded.
	strings.write_byte(&object, '{')
	for index in 0 ..< google.JSON_WALK_KEYS_MAX + 1 {
		if index > 0 {
			strings.write_byte(&object, ',')
		}
		strings.write_string(&object, `"k`)
		strings.write_int(&object, index)
		strings.write_string(&object, `":0`)
	}
	strings.write_string(&object, `,"k0":1}`)
	testing.expect_value(t, json_walk_whole(strings.to_string(object)), google.Error_Kind.None)
}

Json_Walk_Seen :: struct {
	keys:   [8]string,
	count:  int,
	name:   [16]u8,
	copied: string,
}

json_walk_seen_key :: proc(walk: ^google.Json_Walk, key: string, user: rawptr) -> (bool, google.Error) {
	seen := cast(^Json_Walk_Seen)user
	if seen.count < len(seen.keys) {
		seen.keys[seen.count] = strings.clone(key)
		seen.count += 1
	}
	if key != "name" {
		return false, {}
	}
	value, error := google.json_walk_string(walk, seen.name[:])
	seen.copied = value
	return true, error
}

@(test)
json_walk_object_hands_short_keys_to_the_caller :: proc(t: ^testing.T) {
	long := strings.repeat("k", 200)
	defer delete(long)
	text := strings.concatenate({`{"skip":{"name":"inner"},"name":"out\"er","`, long, `":"x","tail":[1]}`})
	defer delete(text)

	seen: Json_Walk_Seen
	defer for key in seen.keys[:seen.count] {
		delete(key)
	}
	walk, open_error := google.json_walk_open(transmute([]u8)text)
	testing.expect_value(t, open_error.kind, google.Error_Kind.None)
	testing.expect_value(t, google.json_walk_object(&walk, json_walk_seen_key, &seen).kind, google.Error_Kind.None)
	testing.expect_value(t, google.json_walk_end(&walk).kind, google.Error_Kind.None)

	// Nested keys are not reported, a key longer than the walker's buffer is
	// skipped unseen, and the consumed value is unescaped into the caller's buffer.
	testing.expect_value(t, seen.count, 3)
	testing.expect_value(t, seen.keys[0], "skip")
	testing.expect_value(t, seen.keys[1], "name")
	testing.expect_value(t, seen.keys[2], "tail")
	testing.expect_value(t, seen.copied, `out"er`)
}

@(test)
json_walk_string_requires_a_string_that_fits :: proc(t: ^testing.T) {
	buffer: [4]u8

	walk, _ := google.json_walk_open(transmute([]u8)string(`"abcd"`))
	value, error := google.json_walk_string(&walk, buffer[:])
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, value, "abcd")
	testing.expect_value(t, google.json_walk_end(&walk).kind, google.Error_Kind.None)

	walk, _ = google.json_walk_open(transmute([]u8)string(`"abcde"`))
	_, error = google.json_walk_string(&walk, buffer[:])
	testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Response)

	// Without a buffer the value is checked and passed over.
	walk, _ = google.json_walk_open(transmute([]u8)string(`"aé"`))
	value, error = google.json_walk_string(&walk, nil)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, value, "")

	walk, _ = google.json_walk_open(transmute([]u8)string(`12`))
	_, error = google.json_walk_string(&walk, buffer[:])
	testing.expect_value(t, error.kind, google.Error_Kind.Invalid_Response)
}

// The walker hands json_string_decode only tokens the tokenizer accepted; an
// invalid escape such as \q is rejected before it, by json_walk_open or
// json_walk_pull (see json_walk_rejects_malformed_and_unrepresentable_input).
@(test)
json_string_decode_reports_the_unescaped_length :: proc(t: ^testing.T) {
	buffer: [8]u8

	n, ok := google.json_string_decode(`"a\nb"`, nil)
	testing.expect(t, ok)
	testing.expect_value(t, n, 3)

	n, ok = google.json_string_decode(`"a\nb"`, buffer[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(buffer[:n]), "a\nb")

	n, ok = google.json_string_decode(`"é"`, buffer[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(buffer[:n]), "é")

	n, ok = google.json_string_decode(`""`, buffer[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 0)

	for quoted in ([]string{``, `"`, `abc`, `"abc`, `abc"`, `"123456789"`, `"12345678\t"`}) {
		_, ok = google.json_string_decode(quoted, buffer[:])
		testing.expectf(t, !ok, "%q", quoted)
	}
}

@(test)
json_number_ok_requires_an_exact_integer_or_a_finite_float :: proc(t: ^testing.T) {
	cases := []struct {
		kind: json.Token_Kind,
		text: string,
		ok:   bool,
	} {
		{.Integer, "9223372036854775807", true},
		{.Integer, "-9223372036854775808", true},
		{.Integer, "9223372036854775808", false},
		{.Float, "1.5e308", true},
		{.Float, "1e309", false},
		{.Float, "-1e309", false},
		{.String, `"1e309"`, true},
		{.Null, "null", true},
	}
	for item in cases {
		testing.expectf(t, google.json_number_ok({kind = item.kind, text = item.text}) == item.ok, "%v %s", item.kind, item.text)
	}
}
