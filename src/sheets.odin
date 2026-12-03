package google

import async "shared:async"
import network_client "shared:surf"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

SHEETS_URL :: "https://sheets.googleapis.com/v4/spreadsheets/"

// url_component of "spreadsheetId,sheets(properties(sheetId,title,gridProperties))".
SHEETS_METADATA_FIELDS :: "spreadsheetId%2Csheets%28properties%28sheetId%2Ctitle%2CgridProperties%29%29"

@(rodata)
JSON_HEADERS := []network_client.Header{{"Content-Type", "application/json"}}

// A Document owns its JSON tree until destroy.
Document :: struct {
	value:     json.Value,
	allocator: mem.Allocator,
}

// One values.get grid. text owns every string byte; rows borrow cell_storage
// and string cells borrow text. There is no JSON value tree.
SHEETS_VALUES_ROWS_MAX :: 8192
SHEETS_VALUES_CELLS_MAX :: 65536

Sheet_Null :: struct {}

Sheet_Cell :: union #no_nil {
	Sheet_Null,
	string,
	i64,
	f64,
	bool,
}

document_destroy :: proc(document: ^Document) {
	if document == nil {
		return
	}

	if document.allocator.procedure != nil {
		json.destroy_value(document.value, document.allocator)
	}

	document^ = {}
}

Values :: struct {
	range:         string,
	rows:          [][]Sheet_Cell,
	text:          []u8,
	cell_storage:  []Sheet_Cell,
	allocator:     mem.Allocator,
}

values_destroy :: proc(values: ^Values) {
	if values == nil {
		return
	}

	if values.allocator.procedure != nil {
		delete(values.text, values.allocator)
		delete(values.cell_storage, values.allocator)
		delete(values.rows, values.allocator)
	}

	values^ = {}
}

Value_Render :: enum {
	Formatted,
	Unformatted,
	Formula,
}

Value_Input :: enum {
	Raw,
	User_Entered,
}

// Send exact monetary decimal strings when precision must survive JSON. An
// integer is also exact; floating-point cells are an explicit caller choice.
Cell :: union {
	string,
	i64,
	f64,
	bool,
}

Value_Update :: struct {
	range:  string,
	values: [][]Cell,
}

Write_Result :: struct {
	updated_rows, updated_columns, updated_cells, updated_sheets: i64,
}

sheets_values_get :: proc(
	client: ^Client,
	spreadsheet_id, range: string,
	now: i64,
	render: Value_Render = .Formatted,
) -> (
	Values,
	Error,
) {
	if !spreadsheet_id_valid(spreadsheet_id) || !range_valid(range) {
		return {}, {kind = .Invalid_Range}
	}

	render_name: string
	switch render {
	case .Formatted:
		render_name = "FORMATTED_VALUE"
	case .Unformatted:
		render_name = "UNFORMATTED_VALUE"
	case .Formula:
		render_name = "FORMULA"
	case:
		return {}, {kind = .Invalid_Request}
	}
	escaped := url_component(range)
	defer delete(escaped)
	url := fmt.aprintf(
		"%s%s/values/%s?majorDimension=ROWS&valueRenderOption=%s",
		SHEETS_URL,
		spreadsheet_id,
		escaped,
		render_name,
	)
	defer delete(url)
	response, err := authenticated_request(client, {method = .GET, url = url}, now)

	if err.kind != .None {
		return {}, err
	}

	defer network_client.response_destroy(&response)
	values, decode_error := sheets_values_decode(response.body)

	if decode_error.kind == .Allocation_Failed {
		return {}, google_allocation_error(.Response_Received, response.status)
	}

	return values, decode_error
}

// Copies the grid out of one values.get body. Row and cell caps fail before
// the grid is stored. The body is not parsed into a JSON tree.
sheets_values_decode :: proc(body: []u8) -> (Values, Error) {
	size, error := sheets_values_walk(body, nil, 0)

	if error.kind != .None {
		return {}, error
	}

	values := Values {
		allocator = context.allocator,
	}

	if size.text_len > 0 {
		text, alloc_error := make([]u8, size.text_len)

		if alloc_error != nil {
			return {}, {kind = .Allocation_Failed}
		}

		values.text = text
	}

	if size.cells > 0 {
		storage, alloc_error := make([]Sheet_Cell, size.cells)

		if alloc_error != nil {
			values_destroy(&values)
			return {}, {kind = .Allocation_Failed}
		}

		values.cell_storage = storage
	}

	if size.rows > 0 {
		rows, alloc_error := make([][]Sheet_Cell, size.rows)

		if alloc_error != nil {
			values_destroy(&values)
			return {}, {kind = .Allocation_Failed}
		}

		values.rows = rows
	}

	_, error = sheets_values_walk(body, &values, size.range_len)

	if error.kind != .None {
		values_destroy(&values)
		return {}, error
	}

	return values, {}
}

Sheet_Grid_Size :: struct {
	rows, cells, text_len, range_len: int,
}

Sheet_Parse :: struct {
	values:     ^Values,
	size:       Sheet_Grid_Size,
	range_at:   int,
	cursor:     int,
	seen_range: bool,
	seen_values: bool,
	seen_dimension: bool,
}

sheets_values_walk :: proc(body: []u8, values: ^Values, range_at: int) -> (Sheet_Grid_Size, Error) {
	walk, error := json_walk_open(body)

	if error.kind != .None {
		return {}, error
	}

	parse := Sheet_Parse {
		values   = values,
		range_at = range_at,
		cursor   = range_at,
	}
	error = json_walk_object(&walk, sheets_values_on_key, &parse)

	if error.kind != .None {
		return {}, error
	}

	if error = json_walk_end(&walk); error.kind != .None {
		return {}, error
	}

	if !parse.seen_range {
		return {}, {kind = .Invalid_Response}
	}

	if values != nil {
		if parse.size.text_len != len(values.text) ||
		   parse.size.cells != len(values.cell_storage) ||
		   parse.size.rows != len(values.rows) ||
		   parse.cursor != len(values.text) {
			return {}, {kind = .Invalid_Response}
		}

		if range_at == 0 {
			values.range = ""
		} else {
			values.range = string(values.text[:range_at])
		}
	}

	return parse.size, {}
}

sheets_values_on_key :: proc(walk: ^Json_Walk, key: string, user: rawptr) -> (consumed: bool, error: Error) {
	parse := cast(^Sheet_Parse)user

	switch key {
	case "range":
		return true, sheets_take_range(walk, parse)
	case "majorDimension":
		return true, sheets_take_dimension(walk, parse)
	case "values":
		if parse.seen_values {
			return true, {kind = .Invalid_Response}
		}
		rows_error := sheets_take_rows(walk, parse)
		if rows_error.kind == .None {
			parse.seen_values = true
		}
		return true, rows_error
	}

	return false, {}
}

sheets_take_range :: proc(walk: ^Json_Walk, parse: ^Sheet_Parse) -> Error {
	if parse.seen_range || walk.token.kind != .String {
		return {kind = .Invalid_Response}
	}

	n, ok := json_string_decode(walk.token.text, nil)

	if !ok {
		return {kind = .Invalid_Response}
	}

	if parse.values != nil {
		if n != parse.range_at || n > len(parse.values.text) {
			return {kind = .Invalid_Response}
		}

		if _, copied := json_string_decode(walk.token.text, parse.values.text[:n]); !copied {
			return {kind = .Invalid_Response}
		}
	}

	parse.seen_range = true
	parse.size.range_len = n
	parse.size.text_len += n

	return json_walk_pull(walk)
}

sheets_take_dimension :: proc(walk: ^Json_Walk, parse: ^Sheet_Parse) -> Error {
	if parse.seen_dimension {
		return {kind = .Invalid_Response}
	}

	buf: [16]u8
	value, error := json_walk_string(walk, buf[:])

	if error.kind != .None || value != "ROWS" {
		return {kind = .Invalid_Response}
	}

	parse.seen_dimension = true
	return {}
}

sheets_take_rows :: proc(walk: ^Json_Walk, parse: ^Sheet_Parse) -> Error {
	if walk.token.kind != .Open_Bracket || walk.depth >= JSON_WALK_DEPTH_MAX {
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
		if error := sheets_take_row(walk, parse); error.kind != .None {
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

sheets_take_row :: proc(walk: ^Json_Walk, parse: ^Sheet_Parse) -> Error {
	if walk.token.kind != .Open_Bracket || walk.depth >= JSON_WALK_DEPTH_MAX {
		return {kind = .Invalid_Response}
	}

	if parse.size.rows >= SHEETS_VALUES_ROWS_MAX {
		return {kind = .Limit_Exceeded}
	}

	walk.depth += 1
	defer walk.depth -= 1
	row_start := parse.size.cells

	if error := json_walk_pull(walk); error.kind != .None {
		return error
	}

	if walk.token.kind != .Close_Bracket {
		for {
			if error := sheets_take_cell(walk, parse); error.kind != .None {
				return error
			}

			if walk.token.kind == .Close_Bracket {
				break
			}

			if walk.token.kind != .Comma || json_walk_pull(walk).kind != .None || walk.token.kind == .Close_Bracket {
				return {kind = .Invalid_Response}
			}
		}
	}

	if error := json_walk_pull(walk); error.kind != .None {
		return error
	}

	if parse.values != nil {
		if parse.size.rows >= len(parse.values.rows) {
			return {kind = .Invalid_Response}
		}

		parse.values.rows[parse.size.rows] = parse.values.cell_storage[row_start:parse.size.cells]
	}

	parse.size.rows += 1

	return {}
}

sheets_take_cell :: proc(walk: ^Json_Walk, parse: ^Sheet_Parse) -> Error {
	if parse.size.cells >= SHEETS_VALUES_CELLS_MAX {
		return {kind = .Limit_Exceeded}
	}

	cell: Sheet_Cell

	#partial switch walk.token.kind {
	case .Null:
		cell = Sheet_Null{}
	case .True:
		cell = true
	case .False:
		cell = false
	case .Integer:
		integer, valid := strconv.parse_i64(walk.token.text)

		if !valid {
			return {kind = .Invalid_Response}
		}

		cell = integer
	case .Float:
		number, valid := strconv.parse_f64(walk.token.text)

		if !valid || math.is_inf(number) || math.is_nan(number) {
			return {kind = .Invalid_Response}
		}

		cell = number
	case .String:
		n, ok := json_string_decode(walk.token.text, nil)

		if !ok {
			return {kind = .Invalid_Response}
		}

		if parse.values != nil {
			if parse.cursor + n > len(parse.values.text) {
				return {kind = .Invalid_Response}
			}

			if _, copied := json_string_decode(walk.token.text, parse.values.text[parse.cursor:]); !copied {
				return {kind = .Invalid_Response}
			}

			cell = string(parse.values.text[parse.cursor:parse.cursor + n])
		}

		parse.cursor += n
		parse.size.text_len += n
	case:
		return {kind = .Invalid_Response}
	}

	if error := json_walk_pull(walk); error.kind != .None {
		return error
	}

	if parse.values != nil {
		if parse.size.cells >= len(parse.values.cell_storage) {
			return {kind = .Invalid_Response}
		}

		parse.values.cell_storage[parse.size.cells] = cell
	}

	parse.size.cells += 1

	return {}
}

// Missing trailing rows and cells are empty. A stored null is Sheet_Null.
sheets_cell :: proc(values: ^Values, row, column: int) -> Sheet_Cell {
	if values == nil || row < 0 || column < 0 || row >= len(values.rows) {
		return Sheet_Null{}
	}

	cells := values.rows[row]

	if column >= len(cells) {
		return Sheet_Null{}
	}

	return cells[column]
}

// One POST writes one or more exact ranges. No retry/append heuristic can turn
// a lost response into an automatic duplicate accounting entry.
sheets_values_write :: proc(
	client: ^Client,
	spreadsheet_id: string,
	updates: []Value_Update,
	now: i64,
	input: Value_Input = .User_Entered,
) -> (
	Write_Result,
	Error,
) {
	if !spreadsheet_id_valid(spreadsheet_id) || len(updates) == 0 {
		return {}, {kind = .Invalid_Request}
	}

	for update in updates {
		if !range_valid(update.range) || len(update.values) == 0 {
			return {}, {kind = .Invalid_Range}
		}

		for row in update.values {
			if len(row) == 0 {
				return {}, {kind = .Invalid_Request}
			}
		}
	}
	mode: string
	switch input {
	case .Raw:
		mode = "RAW"
	case .User_Entered:
		mode = "USER_ENTERED"
	case:
		return {}, {kind = .Invalid_Request}
	}
	body, je := json.marshal(struct {
		valueInputOption: string,
		data:             []Value_Update,
	}{mode, updates})
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)
	url := fmt.aprintf("%s%s/values:batchUpdate", SHEETS_URL, spreadsheet_id)
	defer delete(url)
	document, err := google_request(client, {method = .POST, url = url, headers = JSON_HEADERS, body = body}, now)
	if err.kind != .None {
		return {}, err
	}

	defer document_destroy(&document)
	return sheets_write_result_decode(document, spreadsheet_id)
}

sheets_write_result_decode :: proc(document: Document, spreadsheet_id: string) -> (Write_Result, Error) {
	object, _ := document.value.(json.Object)
	result: Write_Result

	for pair in ([]struct {
			name:  string,
			value: ^i64,
		} {
			{"totalUpdatedRows", &result.updated_rows},
			{"totalUpdatedColumns", &result.updated_columns},
			{"totalUpdatedCells", &result.updated_cells},
			{"totalUpdatedSheets", &result.updated_sheets},
		}) {
		// Protobuf JSON omits zero counters.
		value, present := object[pair.name]
		if !present {
			continue
		}

		count, count_ok := value.(json.Integer)
		if !count_ok || count < 0 {
			return {}, {kind = .Invalid_Response}
		}

		pair.value^ = count
	}

	returned_id, id_ok := object["spreadsheetId"].(json.String)

	if !id_ok || returned_id != spreadsheet_id {
		return {}, {kind = .Invalid_Response}
	}

	return result, {}
}

sheets_metadata :: proc(client: ^Client, spreadsheet_id: string, now: i64) -> (Document, Error) {
	if !spreadsheet_id_valid(spreadsheet_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf("%s%s?includeGridData=false&fields=%s", SHEETS_URL, spreadsheet_id, SHEETS_METADATA_FIELDS)
	defer delete(url)

	return google_request(client, {method = .GET, url = url}, now)
}

// Typed business operations can compose Google's batchUpdate requests for
// formatting, data validation, tabs and grid growth without another HTTP layer.
sheets_batch_update :: proc(client: ^Client, spreadsheet_id: string, body: []u8, now: i64) -> (Document, Error) {
	if !spreadsheet_id_valid(spreadsheet_id) || len(body) == 0 || len(body) > async.HTTP_DEFAULT_MAX_BODY_SIZE {
		return {}, {kind = .Invalid_Request}
	}

	value, je := decode_json(body)

	if je != .None {
		return {}, {kind = .Invalid_Request}
	}

	defer json.destroy_value(value)
	object, object_ok := value.(json.Object)

	if !object_ok {
		return {}, {kind = .Invalid_Request}
	}

	requests, requests_ok := object["requests"].(json.Array)

	if !requests_ok || len(requests) == 0 {
		return {}, {kind = .Invalid_Request}
	}

	for request in requests {
		if _, ok := request.(json.Object); !ok {
			return {}, {kind = .Invalid_Request}
		}
	}

	url := fmt.aprintf("%s%s:batchUpdate", SHEETS_URL, spreadsheet_id)
	defer delete(url)

	return google_request(client, {method = .POST, url = url, headers = JSON_HEADERS, body = body}, now)
}

sheets_developer_metadata_get :: proc(
	client: ^Client,
	spreadsheet_id: string,
	metadata_id: i32,
	now: i64,
) -> (
	Document,
	Error,
) {
	if !spreadsheet_id_valid(spreadsheet_id) || metadata_id <= 0 {
		return {}, {kind = .Invalid_Request}
	}
	url := fmt.aprintf("%s%s/developerMetadata/%d", SHEETS_URL, spreadsheet_id, metadata_id)
	defer delete(url)
	return google_request(client, {method = .GET, url = url}, now)
}

google_request :: proc(client: ^Client, request: network_client.Request, now: i64) -> (Document, Error) {
	response, err := authenticated_request(client, request, now)

	if err.kind != .None {
		return {}, err
	}

	defer network_client.response_destroy(&response)

	return response_document(response)
}

// The body must be exactly one JSON object; the Document owns the parsed tree.
response_document :: proc(response: network_client.Response) -> (Document, Error) {
	value, je := decode_json(response.body)

	if je != .None {
		json.destroy_value(value)

		if je == .Out_Of_Memory {
			return {}, google_allocation_error(.Response_Received, response.status)
		}

		return {}, {kind = .Invalid_Response, status = response.status}
	}

	if _, ok := value.(json.Object); !ok {
		json.destroy_value(value)
		return {}, {kind = .Invalid_Response}
	}

	return {value = value, allocator = context.allocator}, {}
}

spreadsheet_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 256 {
		return false
	}

	for c in id {
		if !is_alphanumeric(c) && c != '-' && c != '_' {
			return false
		}
	}

	return true
}

range_valid :: proc(range: string) -> bool {
	if len(range) == 0 || len(range) > 2048 || !utf8.valid_string(range) {
		return false
	}

	for c in range {
		if c < 32 || c == 127 {
			return false
		}
	}

	return true
}

// All indexes are one-based. Quoting also escapes apostrophes in tab names.
a1_range :: proc(
	tab: string,
	row, column: int,
	rows: int = 1,
	columns: int = 1,
	open_end: bool = false,
) -> (
	string,
	Error,
) {
	if !range_valid(tab) ||
	   row < 1 ||
	   column < 1 ||
	   rows < 1 ||
	   columns < 1 ||
	   row > cast(int)max(i32) ||
	   column > cast(int)max(i32) ||
	   rows > cast(int)max(i32) - row + 1 ||
	   columns > cast(int)max(i32) - column + 1 {
		return "", {kind = .Invalid_Range}
	}

	first_buffer, last_buffer: [COLUMN_LETTERS_MAX]u8
	first := column_letters(first_buffer[:], column)
	last := column_letters(last_buffer[:], column + columns - 1)
	quoted, quoted_allocated := strings.replace_all(tab, "'", "''")
	defer if quoted_allocated {
		delete(quoted)
	}

	if open_end {
		return fmt.aprintf("'%s'!%s%d:%s", quoted, first, row, last), {}
	}

	if rows == 1 && columns == 1 {
		return fmt.aprintf("'%s'!%s%d", quoted, first, row), {}
	}

	return fmt.aprintf("'%s'!%s%d:%s%d", quoted, first, row, last, row + rows - 1), {}
}

// Enough for every column a1_range accepts (up to max(i32)).
COLUMN_LETTERS_MAX :: 8

// Writes the A1 column name of a one-based column number at the end of buffer
// and returns that slice of it; "" when number < 1 or buffer is too short.
column_letters :: proc(buffer: []u8, number: int) -> string {
	at, n := len(buffer), number

	for n > 0 {
		if at == 0 {
			return ""
		}

		n -= 1
		at -= 1
		buffer[at] = 'A' + cast(u8)(n % 26)
		n /= 26
	}

	return string(buffer[at:])
}
