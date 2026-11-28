package tests

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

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
sheets_values_report_row_and_cell_caps_before_storing_them :: proc(t: ^testing.T) {
	over_cells := grid_body(1, google.SHEETS_VALUES_CELLS_MAX + 1)
	defer delete(over_cells)
	over_rows := grid_body(google.SHEETS_VALUES_ROWS_MAX + 1, 0)
	defer delete(over_rows)
	base := context.allocator
	counter := Alloc_Count {
		base = base,
	}
	context.allocator = alloc_counter(&counter)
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

@(test)
drive_list_rejects_an_oversized_page_before_building_its_tree :: proc(t: ^testing.T) {
	base := context.allocator
	counter := Alloc_Count {
		base = base,
	}
	body := files_body(google.DRIVE_PAGE_FILES_MAX + 1, "{}")
	defer delete(body)
	fixture := Fixture {
		t        = t,
		response = body,
		status   = 200,
	}
	previous := context.user_ptr
	context.user_ptr = &fixture
	context.allocator = alloc_counter(&counter)
	defer {
		context.user_ptr = previous
		context.allocator = base
	}
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = fake_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	_, error := google.drive_files_list(&client, "trashed=false", 1000)
	testing.expect_value(t, error.kind, .Limit_Exceeded)
	testing.expect(t, counter.count < 40, "oversized page was parsed into a tree")
	context.allocator = base
	exact := files_body(google.DRIVE_PAGE_FILES_MAX, "{}")
	defer delete(exact)
	fixture.response = exact
	counter.count = 0
	document, exact_error := google.drive_files_list(&client, "trashed=false", 1000)

	if testing.expect_value(t, exact_error.kind, .None) {
		google.document_destroy(&document)
	}

	fixture.response = `{"files":[],"incompleteSearch":true}`
	_, incomplete := google.drive_files_list(&client, "trashed=false", 1000)
	testing.expect_value(t, incomplete.kind, .Invalid_Response)
}

@(test)
drive_operation_lookup_discards_pages_and_reports_its_limits :: proc(t: ^testing.T) {
	peer := Lookup_Peer {
		base = context.allocator,
	}
	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	credentials: google.Credentials
	client := google.Client {
		credentials  = &credentials,
		execute      = lookup_http,
		access_token = "synthetic",
		expires_at   = 10000,
	}
	_, found, missing := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, missing.kind, .None)
	testing.expect(t, !found)
	testing.expect_value(t, peer.calls, 1)
	peer.mode, peer.calls = 1, 0
	_, duplicated, duplicate_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, duplicate_error.kind, .Invalid_Response)
	testing.expect(t, !duplicated)
	testing.expect_value(t, peer.calls, 1)
	peer.mode, peer.calls = 2, 0
	document, located, located_error := google.drive_operation_lookup(&client, "op", 1000)

	if testing.expect(t, located && located_error.kind == .None && peer.calls == 3 && peer.paged) {
		google.document_destroy(&document)
	}

	peer.mode, peer.calls = 3, 0
	_, _, chain_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, chain_error.kind, .Limit_Exceeded)
	testing.expect_value(t, peer.calls, google.DRIVE_LOOKUP_PAGES_MAX)
	peer.mode, peer.calls = 4, 0
	_, _, sized_error := google.drive_operation_lookup(&client, "op", 1000)
	testing.expect_value(t, sized_error.kind, .Limit_Exceeded)
	testing.expect_value(t, peer.calls, 1)
	defer delete(peer.oversized)
	_, _, repeated := google.drive_operation_lookup(&client, "", 1000)
	testing.expect_value(t, repeated.kind, .Invalid_Request)
}

Lookup_Peer :: struct {
	base:   mem.Allocator,
	calls:  int,
	mode:   int,
	paged:  bool,
	oversized: string,
}

lookup_http :: proc(
	request: http.Request,
	config: surf.Config,
	allocator: mem.Allocator,
) -> (
	surf.Response,
	surf.HTTP_Error,
) {
	peer := cast(^Lookup_Peer)context.user_ptr
	peer.calls += 1
	body := `{"files":[]}`

	if strings.contains(request.url, "/files/fixtureid?") {
		body = `{"id":"fixtureid"}`
	} else {
		switch peer.mode {
		case 1:
			body = `{"files":[{"id":"fixtureid"},{"id":"otherfile"}]}`
		case 2:
			if strings.contains(request.url, "pageToken=next") {
				peer.paged = true
				body = `{"files":[]}`
			} else {
				body = `{"files":[{"id":"fixtureid"}],"nextPageToken":"next"}`
			}
		case 3:
			token: [64]u8
			body = fmt.bprintf(
				token[:],
				"%s%d%s",
				`{"files":[],"nextPageToken":"page-`,
				peer.calls,
				`"}`,
			)
		case 4:
			if peer.oversized == "" {
				peer.oversized = files_body(google.DRIVE_PAGE_FILES_MAX + 1, `{"id":"fixtureid"}`)
			}

			body = peer.oversized
		}
	}

	response := surf.Response {
		status    = 200,
		allocator = allocator,
	}
	response.body_storage = make([dynamic]u8, 0, len(body), allocator)
	append(&response.body_storage, ..transmute([]u8)body)
	response.body = response.body_storage[:]

	return response, {}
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

Alloc_Count :: struct {
	base:  mem.Allocator,
	count: int,
}

alloc_counter :: proc(counter: ^Alloc_Count) -> mem.Allocator {
	return {
		procedure = alloc_count_proc,
		data = counter,
	}
}

alloc_count_proc :: proc(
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
	counter := cast(^Alloc_Count)data

	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		counter.count += 1
	}

	return counter.base.procedure(counter.base.data, mode, size, alignment, old, old_size, location)
}
