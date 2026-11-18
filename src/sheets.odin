package google

import http "shared:http"
import network_client "shared:surf"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

SHEETS_URL :: "https://sheets.googleapis.com/v4/spreadsheets/"

// url_component of "spreadsheetId,sheets(properties(sheetId,title,gridProperties))".
SHEETS_METADATA_FIELDS :: "spreadsheetId%2Csheets%28properties%28sheetId%2Ctitle%2CgridProperties%29%29"

@(rodata)
JSON_HEADERS := []http.Header{{"Content-Type", "application/json"}}

// A Document owns its JSON tree; rows/range/cells borrow it until destroy.
Document :: struct {
	value:     json.Value,
	allocator: mem.Allocator,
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
	document: Document,
	range:    string,
	rows:     json.Array,
}

values_destroy :: proc(values: ^Values) {
	if values == nil {
		return
	}

	document_destroy(&values.document)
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
	document, err := google_request(client, {method = .GET, url = url}, now)
	if err.kind != .None {
		return {}, err
	}

	values, decode_error := sheets_values_decode(document)
	if decode_error.kind != .None {
		document_destroy(&document)
	}
	return values, decode_error
}

// The returned rows borrow document; the caller transfers or destroys its ownership.
sheets_values_decode :: proc(document: Document) -> (Values, Error) {
	object, _ := document.value.(json.Object)

	returned_range, range_ok := object["range"].(json.String)

	if !range_ok {
		return {}, {kind = .Invalid_Response}
	}

	dimension, has_dimension := object["majorDimension"]

	if has_dimension {
		name, name_ok := dimension.(json.String)

		if !name_ok || name != "ROWS" {
			return {}, {kind = .Invalid_Response}
		}
	}

	rows: json.Array

	if value, found := object["values"]; found {
		array, array_ok := value.(json.Array)

		if !array_ok {
			return {}, {kind = .Invalid_Response}
		}

		rows = array
	}

	for row in rows {
		cells, row_ok := row.(json.Array)

		if !row_ok {
			return {}, {kind = .Invalid_Response}
		}

		for cell in cells {
			if _, is_array := cell.(json.Array); is_array {
				return {}, {kind = .Invalid_Response}
			}

			if _, is_object := cell.(json.Object); is_object {
				return {}, {kind = .Invalid_Response}
			}
		}
	}

	return {document = document, range = returned_range, rows = rows}, {}
}

// Missing trailing rows/cells are normal in Sheets values responses.
sheets_cell :: proc(values: ^Values, row, column: int) -> json.Value {
	if values == nil || row < 0 || column < 0 || row >= len(values.rows) {
		return json.Null(nil)
	}

	cells, ok := values.rows[row].(json.Array)

	if !ok || column >= len(cells) {
		return json.Null(nil)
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
	if !spreadsheet_id_valid(spreadsheet_id) || len(body) == 0 || len(body) > http.DEFAULT_MAX_BODY_SIZE {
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

google_request :: proc(client: ^Client, request: http.Request, now: i64) -> (Document, Error) {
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
