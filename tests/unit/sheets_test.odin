package unit

import "../support"
import google "shared:google"
import "core:mem"
import "core:strings"
import "core:testing"

@(test)
column_letters_writes_into_the_caller_buffer_without_allocating :: proc(t: ^testing.T) {
	previous := context
	defer context = previous
	context.allocator = mem.nil_allocator()

	buffer: [google.COLUMN_LETTERS_MAX]u8
	cases := []struct {
		number:   int,
		expected: string,
	}{{1, "A"}, {26, "Z"}, {27, "AA"}, {52, "AZ"}, {53, "BA"}, {702, "ZZ"}, {703, "AAA"}, {0, ""}, {-4, ""}}

	for item in cases {
		testing.expect_value(t, google.column_letters(buffer[:], item.number), item.expected)
	}

	testing.expect_value(t, google.column_letters(buffer[:], int(max(i32))), "FXSHRXW")
}

@(test)
column_letters_rejects_a_buffer_that_is_too_short :: proc(t: ^testing.T) {
	buffer: [1]u8
	testing.expect_value(t, google.column_letters(buffer[:], 27), "")
	testing.expect_value(t, google.column_letters(buffer[:], 26), "Z")
}

@(test)
a1_range_formats_single_cell_block_and_open_end_ranges :: proc(t: ^testing.T) {
	cell, cell_error := google.a1_range("Tab", 3, 28)
	defer delete(cell)
	testing.expect_value(t, cell_error.kind, google.Error_Kind.None)
	testing.expect_value(t, cell, "'Tab'!AB3")

	block, block_error := google.a1_range("O'Neil", 2, 1, rows = 4, columns = 27)
	defer delete(block)
	testing.expect_value(t, block_error.kind, google.Error_Kind.None)
	testing.expect_value(t, block, "'O''Neil'!A2:AA5")

	open, open_error := google.a1_range("Tab", 7, 2, columns = 3, open_end = true)
	defer delete(open)
	testing.expect_value(t, open_error.kind, google.Error_Kind.None)
	testing.expect_value(t, open, "'Tab'!B7:D")

	_, bad := google.a1_range("Tab", 0, 1)
	testing.expect_value(t, bad.kind, google.Error_Kind.Invalid_Range)
}

@(test)
sheets_values_keep_scalars_without_a_json_tree :: proc(t: ^testing.T) {
	body := `{"range":"Sheet1!A1:C2","majorDimension":"ROWS","values":[["a\"b","\u00e9",1],[1.5,true,null]]}`
	values, error := google.sheets_values_decode(transmute([]u8)body)

	if !testing.expect_value(t, error.kind, .None) {
		return
	}

	defer google.values_destroy(&values)
	testing.expect_value(t, values.range, "Sheet1!A1:C2")
	testing.expect_value(t, len(values.rows), 2)
	testing.expect_value(t, len(values.rows[0]), 3)
	testing.expect_value(t, len(values.rows[1]), 3)
	text, text_ok := values.rows[0][0].(string)
	accent, accent_ok := values.rows[0][1].(string)
	integer, integer_ok := values.rows[0][2].(i64)
	number, number_ok := values.rows[1][0].(f64)
	flag, flag_ok := values.rows[1][1].(bool)
	_, null_ok := values.rows[1][2].(google.Sheet_Null)
	testing.expect(t, text_ok && text == "a\"b")
	testing.expect(t, accent_ok && accent == "é")
	testing.expect(t, integer_ok && integer == 1)
	testing.expect(t, number_ok && number == 1.5)
	testing.expect(t, flag_ok && flag)
	testing.expect(t, null_ok)
	_, missing := google.sheets_cell(&values, 0, 5).(google.Sheet_Null)
	testing.expect(t, missing)
	absent, absent_error := google.sheets_values_decode(transmute([]u8)string(`{"range":"Sheet1!A1"}`))

	if testing.expect_value(t, absent_error.kind, .None) {
		defer google.values_destroy(&absent)
		testing.expect_value(t, absent.range, "Sheet1!A1")
		testing.expect_value(t, len(absent.rows), 0)
	}

	for bad in ([]string {
			`{"range":"R","majorDimension":"COLUMNS","values":[]}`,
			`{"range":"R","range":"S","values":[]}`,
			`{"values":[]}`,
			`{"range":"R","values":[[[1]]]}`,
			`{"range":"R","values":[] } trailing`,
			`{"range":1,"values":[]}`,
		}) {
		_, bad_error := google.sheets_values_decode(transmute([]u8)bad)
		testing.expect_value(t, bad_error.kind, .Invalid_Response)
	}
}

@(test)
sheets_values_reject_a_second_grid_after_the_key_budget :: proc(t: ^testing.T) {
	body := strings.builder_make()
	defer strings.builder_destroy(&body)
	strings.write_string(&body, `{"range":"Sheet1!A1","majorDimension":"ROWS","values":[["a"]]`)
	for i in 0 ..< 64 {
		strings.write_string(&body, ",\"k")
		strings.write_int(&body, i)
		strings.write_string(&body, `":0`)
	}
	strings.write_string(&body, `,"values":[["b"]]}`)
	duplicate_values_body := strings.to_string(body)
	_, duplicate_values_error := google.sheets_values_decode(transmute([]u8)duplicate_values_body)
	testing.expect_value(t, duplicate_values_error.kind, .Invalid_Response)

	dimension_body := strings.builder_make()
	defer strings.builder_destroy(&dimension_body)
	strings.write_string(&dimension_body, `{"range":"Sheet1!A1","majorDimension":"ROWS","values":[["a"]]`)
	for i in 0 ..< 64 {
		strings.write_string(&dimension_body, ",\"k")
		strings.write_int(&dimension_body, i)
		strings.write_string(&dimension_body, `":0`)
	}
	strings.write_string(&dimension_body, `,"majorDimension":"ROWS"}`)
	duplicate_dimension_body := strings.to_string(dimension_body)
	_, duplicate_dimension_error := google.sheets_values_decode(transmute([]u8)duplicate_dimension_body)
	testing.expect_value(t, duplicate_dimension_error.kind, .Invalid_Response)

	legal_body := `{"range":"Sheet1!A1","majorDimension":"ROWS","values":[["a"]]}`
	values, legal_error := google.sheets_values_decode(transmute([]u8)legal_body)

	if testing.expect_value(t, legal_error.kind, .None) {
		defer google.values_destroy(&values)
		if testing.expect_value(t, len(values.rows), 1) && testing.expect_value(t, len(values.rows[0]), 1) {
			cell, ok := values.rows[0][0].(string)
			testing.expect(t, ok && cell == "a")
		}
	}

	_, duplicate_values_simple_error := google.sheets_values_decode(transmute([]u8)string(`{"range":"Sheet1!A1","majorDimension":"ROWS","values":[["a"]],"values":[["b"]]}`))
	testing.expect_value(t, duplicate_values_simple_error.kind, .Invalid_Response)
}

@(test)
sheets_values_report_row_and_cell_caps_before_storing_them :: proc(t: ^testing.T) {
	over_cells := grid_body(1, google.SHEETS_VALUES_CELLS_MAX + 1)
	defer delete(over_cells)
	over_rows := grid_body(google.SHEETS_VALUES_ROWS_MAX + 1, 0)
	defer delete(over_rows)
	base := context.allocator
	counter := support.Alloc_Count {
		base = base,
	}
	context.allocator = support.alloc_counter(&counter)
	defer context.allocator = base
	_, cell_error := google.sheets_values_decode(transmute([]u8)over_cells)
	testing.expect_value(t, cell_error.kind, .Limit_Exceeded)
	testing.expect_value(t, counter.count, 0)
	counter.count = 0
	_, row_error := google.sheets_values_decode(transmute([]u8)over_rows)
	testing.expect_value(t, row_error.kind, .Limit_Exceeded)
	testing.expect_value(t, counter.count, 0)
	context.allocator = base
	exact_rows := grid_body(google.SHEETS_VALUES_ROWS_MAX, 0)
	defer delete(exact_rows)
	exact, exact_error := google.sheets_values_decode(transmute([]u8)exact_rows)

	if testing.expect_value(t, exact_error.kind, .None) {
		defer google.values_destroy(&exact)
		testing.expect_value(t, len(exact.rows), google.SHEETS_VALUES_ROWS_MAX)
	}

	exact_cells := grid_body(1, google.SHEETS_VALUES_CELLS_MAX)
	defer delete(exact_cells)
	filled, filled_error := google.sheets_values_decode(transmute([]u8)exact_cells)

	if testing.expect_value(t, filled_error.kind, .None) {
		defer google.values_destroy(&filled)
		testing.expect_value(t, len(filled.rows), 1)
		testing.expect_value(t, len(filled.rows[0]), google.SHEETS_VALUES_CELLS_MAX)
	}
}

grid_body :: proc(rows, cells: int) -> string {
	builder: strings.Builder
	strings.write_string(&builder, `{"range":"R","values":[`)

	for row in 0 ..< rows {
		if row > 0 {
			strings.write_byte(&builder, ',')
		}

		strings.write_byte(&builder, '[')

		for cell in 0 ..< cells {
			if cell > 0 {
				strings.write_byte(&builder, ',')
			}

			strings.write_string(&builder, "null")
		}

		strings.write_byte(&builder, ']')
	}

	strings.write_string(&builder, `]}`)

	return strings.to_string(builder)
}

@(test)
spreadsheet_id_and_range_validators_reject_unsafe_text :: proc(t: ^testing.T) {
	testing.expect(t, google.spreadsheet_id_valid("1AbC-def_123"))
	for id in ([]string{"", "a/b", "a b", "a.b", "a%2F", "é"}) {
		testing.expectf(t, !google.spreadsheet_id_valid(id), "%q", id)
	}
	longest := strings.repeat("a", 256)
	defer delete(longest)
	testing.expect(t, google.spreadsheet_id_valid(longest))
	too_long := strings.repeat("a", 257)
	defer delete(too_long)
	testing.expect(t, !google.spreadsheet_id_valid(too_long))

	for range in ([]string{"Sheet1!A1:B2", "'Tab é'!A:A", "A1"}) {
		testing.expectf(t, google.range_valid(range), "%q", range)
	}
	for range in ([]string{"", "A1\n", "A1\x00", "A1\x7f", "\xff"}) {
		testing.expectf(t, !google.range_valid(range), "%q", range)
	}
	long_range := strings.repeat("A", 2049)
	defer delete(long_range)
	testing.expect(t, !google.range_valid(long_range))
}

@(test)
a1_range_rejects_out_of_grid_and_overflowing_spans :: proc(t: ^testing.T) {
	limit := int(max(i32))
	ok_cases := []struct {
		row, column, rows, columns: int,
	} {{limit, limit, 1, 1}, {1, 1, limit, limit}}
	for item in ok_cases {
		value, error := google.a1_range("T", item.row, item.column, item.rows, item.columns)
		defer delete(value)
		testing.expectf(t, error.kind == .None, "%v", item)
	}

	bad_cases := []struct {
		tab:                        string,
		row, column, rows, columns: int,
	} {
		{"T", 1, 0, 1, 1},
		{"T", 1, 1, 0, 1},
		{"T", 1, 1, 1, 0},
		{"T", limit + 1, 1, 1, 1},
		{"T", 1, limit + 1, 1, 1},
		{"T", 2, 1, limit, 1},
		{"T", 1, 2, 1, limit},
		{"", 1, 1, 1, 1},
		{"Tab\n", 1, 1, 1, 1},
	}
	for item in bad_cases {
		_, error := google.a1_range(item.tab, item.row, item.column, item.rows, item.columns)
		testing.expectf(t, error.kind == .Invalid_Range, "%v", item)
	}
}

@(test)
sheets_write_result_decode_requires_the_requested_spreadsheet :: proc(t: ^testing.T) {
	decode :: proc(body, id: string) -> (google.Write_Result, google.Error) {
		value, json_error := google.decode_json(transmute([]u8)body)
		if json_error != .None {
			return {}, {kind = .Invalid_Response}
		}
		document := google.Document {
			value     = value,
			allocator = context.allocator,
		}
		defer google.document_destroy(&document)
		return google.sheets_write_result_decode(document, id)
	}

	result, error := decode(
		`{"spreadsheetId":"s1","totalUpdatedRows":2,"totalUpdatedColumns":3,"totalUpdatedCells":6,"totalUpdatedSheets":1}`,
		"s1",
	)
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, result.updated_rows, 2)
	testing.expect_value(t, result.updated_columns, 3)
	testing.expect_value(t, result.updated_cells, 6)
	testing.expect_value(t, result.updated_sheets, 1)

	// Protobuf JSON omits zero counters.
	result, error = decode(`{"spreadsheetId":"s1"}`, "s1")
	testing.expect_value(t, error.kind, google.Error_Kind.None)
	testing.expect_value(t, result, google.Write_Result{})

	for body in ([]string {
			`{"spreadsheetId":"other"}`,
			`{}`,
			`{"spreadsheetId":1}`,
			`{"spreadsheetId":"s1","totalUpdatedCells":-1}`,
			`{"spreadsheetId":"s1","totalUpdatedCells":"6"}`,
			`{"spreadsheetId":"s1","totalUpdatedCells":6.5}`,
			`[]`,
		}) {
		_, error = decode(body, "s1")
		testing.expectf(t, error.kind == .Invalid_Response, "%s", body)
	}
}
