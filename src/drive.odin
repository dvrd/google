package google

import network_client "shared:surf"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

DRIVE_SCOPE :: "https://www.googleapis.com/auth/drive"
DRIVE_FILES_URL :: "https://www.googleapis.com/drive/v3/files"
DRIVE_FOLDER_MIME :: "application/vnd.google-apps.folder"

Drive_Metadata :: struct {
	name:          string,
	mimeType:      string,
	parents:       []string `json:"parents,omitempty"`,
	appProperties: map[string]string `json:"appProperties,omitempty"`,
}

// Query literals have their own escaping, before the entire query is URL encoded.
drive_query_literal :: proc(value: string) -> string {
	builder: strings.Builder
	strings.write_byte(&builder, '\'')

	for c in transmute([]u8)value {
		if c == '\'' || c == '\\' {
			strings.write_byte(&builder, '\\')
		}

		strings.write_byte(&builder, c)
	}

	strings.write_byte(&builder, '\'')

	return strings.to_string(builder)
}

// Returns owned JSON, including nextPageToken. Callers must follow pagination;
// treating the first page as a complete folder can allocate duplicate numbers.
drive_files_list :: proc(client: ^Client, query: string, now: i64, page_token := "") -> (Document, Error) {
	url, url_error := drive_list_url(query, page_token)

	if url_error.kind != .None {
		return {}, url_error
	}

	defer delete(url)

	return drive_files_fetch(client, string(url), now, page_token)
}

// The file-count limit is applied to the raw body before a page is parsed.
drive_files_fetch :: proc(client: ^Client, url: string, now: i64, page_token: string) -> (Document, Error) {
	response, error := authenticated_request(client, {method = .GET, url = url}, now)

	if error.kind != .None {
		return {}, error
	}

	defer network_client.response_destroy(&response)

	if admitted := drive_files_admit(response.body); admitted.kind != .None {
		return {}, admitted
	}

	document, doc_error := response_document(response)

	if doc_error.kind != .None {
		return {}, doc_error
	}

	if page_error := drive_files_page_validate(&document, page_token); page_error.kind != .None {
		document_destroy(&document)
		return {}, page_error
	}

	return document, {}
}

DRIVE_FILE_FIELDS_BYTES_MAX :: 512
DRIVE_EXPORT_MIME_BYTES_MAX :: 128

// Like drive_files_list, with the caller's page size and file fields: a Drive
// files(...) selector of at most DRIVE_FILE_FIELDS_BYTES_MAX bytes of
// [A-Za-z0-9,_]. Returns owned JSON, including nextPageToken.
drive_files_list_fields :: proc(
	client: ^Client,
	query, file_fields: string,
	page_size: int,
	now: i64,
	page_token := "",
) -> (
	Document,
	Error,
) {
	if !drive_file_fields_valid(file_fields) || page_size < 1 || page_size > DRIVE_PAGE_FILES_MAX {
		return {}, {kind = .Invalid_Request}
	}

	suffix := fmt.aprintf(
		"&pageSize=%d&supportsAllDrives=true&includeItemsFromAllDrives=true" +
		"&fields=nextPageToken,incompleteSearch,files(%s)",
		page_size,
		file_fields,
	)
	defer delete(suffix)
	url, url_error := drive_list_url(query, page_token, suffix)

	if url_error.kind != .None {
		return {}, url_error
	}

	defer delete(url)

	return drive_files_fetch(client, string(url), now, page_token)
}

drive_file_fields_valid :: proc(file_fields: string) -> bool {
	if len(file_fields) == 0 || len(file_fields) > DRIVE_FILE_FIELDS_BYTES_MAX {
		return false
	}

	for c in transmute([]u8)file_fields {
		if !is_alphanumeric(c) && c != ',' && c != '_' {
			return false
		}
	}

	return true
}

// Exports a Google-native file (Docs, Sheets, Slides, Drawings) as export_mime, a
// lowercase media type such as "application/pdf". Owns the returned HTTP
// response; Drive refuses exports above its own size limit.
drive_file_export :: proc(client: ^Client, file_id, export_mime: string, now: i64) -> (network_client.Response, Error) {
	if !spreadsheet_id_valid(file_id) || !drive_export_mime_valid(export_mime) {
		return {}, {kind = .Invalid_Request}
	}

	encoded, allocated := strings.replace_all(export_mime, "/", "%2F")
	defer if allocated {
		delete(encoded)
	}
	url := fmt.aprintf("%s/%s/export?mimeType=%s", DRIVE_FILES_URL, file_id, encoded)
	defer delete(url)

	return authenticated_request(client, {method = .GET, url = url}, now)
}

drive_export_mime_valid :: proc(export_mime: string) -> bool {
	if len(export_mime) == 0 || len(export_mime) > DRIVE_EXPORT_MIME_BYTES_MAX {
		return false
	}

	for c in transmute([]u8)export_mime {
		if !is_lower(c) && !is_digit(c) && c != '.' && c != '-' && c != '/' {
			return false
		}
	}

	return true
}

drive_upload_mime_valid :: proc(upload_mime: string) -> bool {
	if len(upload_mime) == 0 || len(upload_mime) > DRIVE_EXPORT_MIME_BYTES_MAX {
		return false
	}

	slash_count := 0
	for c, i in transmute([]u8)upload_mime {
		if c == '/' {
			slash_count += 1
			if i == 0 || i == len(upload_mime) - 1 {
				return false
			}
		} else if !is_lower(c) && !is_upper(c) && !is_digit(c) && c != '+' && c != '.' && c != '-' {
			return false
		}
	}

	return slash_count == 1
}

drive_file_get :: proc(client: ^Client, file_id: string, now: i64) -> (Document, Error) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf(
		"%s/%s?supportsAllDrives=true&" + "fields=id,name,mimeType,parents,webViewLink,appProperties,trashed",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)

	return google_request(client, {method = .GET, url = url}, now)
}

// Owns the returned HTTP response, including binary body; use response_destroy.
drive_file_download :: proc(client: ^Client, file_id: string, now: i64) -> (network_client.Response, Error) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf("%s/%s?alt=media&supportsAllDrives=true", DRIVE_FILES_URL, file_id)
	defer delete(url)

	return authenticated_request(client, {method = .GET, url = url}, now)
}

drive_file_create :: proc(client: ^Client, metadata: Drive_Metadata, now: i64) -> (Document, Error) {
	if metadata.name == "" {
		return {}, {kind = .Invalid_Request}
	}

	body, je := json.marshal(metadata)

	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)

	return google_request(
		client,
		{
			method = .POST,
			url = DRIVE_FILES_URL + "?supportsAllDrives=true&fields=id,name,webViewLink,appProperties",
			headers = JSON_HEADERS,
			body = body,
		},
		now,
	)
}

// An operation marker permits reconciliation after an ambiguous upload. The
// caller must query this marker before retrying: Drive POST is not idempotent.
drive_operation_query :: proc(operation_key: string) -> string {
	literal := drive_query_literal(operation_key)
	defer delete(literal)
	// Drive's literal braces must not be interpreted as formatter placeholders.
	return strings.concatenate(
		{"trashed = false and appProperties has { key='botOperation' and value=", literal, " }"},
	)
}

drive_file_upload :: proc(
	client: ^Client,
	metadata: Drive_Metadata,
	content: []u8,
	now: i64,
	content_mime: string = "",
) -> (
	Document,
	Error,
) {
	if metadata.name == "" || metadata.mimeType == "" || len(content) == 0 {
		return {}, {kind = .Invalid_Request}
	}
	part_mime := content_mime if content_mime != "" else metadata.mimeType
	if !drive_upload_mime_valid(part_mime) {
		return {}, {kind = .Invalid_Request}
	}

	encoded, je := json.marshal(metadata)
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(encoded)
	boundary := strings.clone("bot_mesa_drive_multipart_boundary")
	defer delete(boundary)
	// Prevent the bytes, metadata, or part header from colliding with MIME framing.
	for extra in 0 ..= 64 {
		if !strings.contains(cast(string)content, boundary) &&
		   !strings.contains(cast(string)encoded, boundary) &&
		   !strings.contains(part_mime, boundary) {
			break
		}
		if extra == 64 {
			return {}, {kind = .Invalid_Request}
		}
		grown := fmt.aprintf("%s_", boundary)
		if grown == "" {
			return {}, google_allocation_error(.Not_Sent, 0)
		}
		delete(boundary)
		boundary = grown
	}
	body := fmt.aprintf(
		"--%s\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n%s\r\n" +
		"--%s\r\nContent-Type: %s\r\n\r\n%s\r\n--%s--\r\n",
		boundary,
		encoded,
		boundary,
		part_mime,
		content,
		boundary,
	)
	if body == "" {
		return {}, google_allocation_error(.Not_Sent, 0)
	}
	defer delete(body)
	content_type := fmt.aprintf("multipart/related; boundary=%s", boundary)
	defer delete(content_type)
	return google_request(
		client,
		{
			method = .POST,
			url = "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&" +
			"supportsAllDrives=true&fields=id,name,webViewLink,appProperties",
			headers = []network_client.Header{{"Content-Type", content_type}},
			body = transmute([]u8)body,
		},
		now,
	)
}

// Changing parents uses addParents/removeParents, not the read-only parents
// metadata field. Supplying both supports one atomic move out of _REVISAR.
drive_file_update :: proc(
	client: ^Client,
	file_id: string,
	metadata: Drive_Metadata,
	now: i64,
	add_parent := "",
	remove_parent := "",
) -> (
	Document,
	Error,
) {
	if !spreadsheet_id_valid(file_id) ||
	   len(metadata.parents) != 0 ||
	   (add_parent != "" && !spreadsheet_id_valid(add_parent)) ||
	   (remove_parent != "" && !spreadsheet_id_valid(remove_parent)) {
		return {}, {kind = .Invalid_Request}
	}

	body, je := json.marshal(struct {
		name:          string `json:"name,omitempty"`,
		mimeType:      string `json:"mimeType,omitempty"`,
		appProperties: map[string]string `json:"appProperties,omitempty"`,
	}{metadata.name, metadata.mimeType, metadata.appProperties})
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)
	url := strings.concatenate(
		{
			DRIVE_FILES_URL,
			"/",
			file_id,
			"?supportsAllDrives=true&fields=id,name,parents,webViewLink,appProperties",
			"&addParents=" if add_parent != "" else "",
			add_parent,
			"&removeParents=" if remove_parent != "" else "",
			remove_parent,
		},
	)
	defer delete(url)
	return google_request(client, {method = .PATCH, url = url, headers = JSON_HEADERS, body = body}, now)
}

// Trashing is reversible and idempotent. A cancellation journal can safely
// retry this PATCH after losing the HTTP response.
drive_file_trash :: proc(client: ^Client, file_id: string, now: i64, is_trashed := true) -> (Document, Error) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	body, je := json.marshal(struct {
		trashed: bool,
	}{is_trashed})
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)
	url := fmt.aprintf("%s/%s?supportsAllDrives=true&fields=id,trashed", DRIVE_FILES_URL, file_id)
	defer delete(url)

	return google_request(client, {method = .PATCH, url = url, headers = JSON_HEADERS, body = body}, now)
}

drive_file_copy :: proc(client: ^Client, file_id: string, metadata: Drive_Metadata, now: i64) -> (Document, Error) {
	if !spreadsheet_id_valid(file_id) || metadata.name == "" {
		return {}, {kind = .Invalid_Request}
	}

	body, je := json.marshal(metadata)

	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)
	url := fmt.aprintf(
		"%s/%s/copy?supportsAllDrives=true&fields=id,name,webViewLink,appProperties",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)

	return google_request(client, {method = .POST, url = url, headers = JSON_HEADERS, body = body}, now)
}

// Reconcile a potentially successful POST across result pages. Duplicate
// markers fail closed. Each page is read and discarded before the next
// request; only one matching id is retained. A longer page chain is
// Limit_Exceeded.
drive_operation_lookup :: proc(client: ^Client, operation_key: string, now: i64) -> (Document, bool, Error) {
	if operation_key == "" {
		return {}, false, {kind = .Invalid_Request}
	}

	query := drive_operation_query(operation_key)
	defer delete(query)
	page, found_id := "", ""
	defer {
		delete(page)
		delete(found_id)
	}

	for _ in 0 ..< DRIVE_LOOKUP_PAGES_MAX {
		done, result, found, step_error := drive_lookup_step(client, query, &page, &found_id, now)

		if done {
			return result, found, step_error
		}
	}

	return {}, false, {kind = .Limit_Exceeded}
}

// One page lives only inside this call. page and found_id outlive it.
drive_lookup_step :: proc(
	client: ^Client,
	query: string,
	page, found_id: ^string,
	now: i64,
) -> (
	done: bool,
	result: Document,
	found: bool,
	error: Error,
) {
	url, url_error := drive_list_url(query, page^)

	if url_error.kind != .None {
		return true, {}, false, url_error
	}

	defer delete(url)
	response, err := authenticated_request(client, {method = .GET, url = string(url)}, now)

	if err.kind != .None {
		return true, {}, false, err
	}

	defer network_client.response_destroy(&response)

	if admitted := drive_files_admit(response.body); admitted.kind != .None {
		return true, {}, false, admitted
	}

	collected, collect_error := drive_lookup_collect(response.body)

	if collect_error.kind == .Allocation_Failed {
		drive_lookup_clear(&collected)
		return true, {}, false, google_allocation_error(.Response_Received, response.status)
	}

	if collect_error.kind != .None {
		drive_lookup_clear(&collected)
		return true, {}, false, collect_error
	}

	defer drive_lookup_clear(&collected)

	if collected.duplicate || (collected.id != "" && found_id^ != "") {
		return true, {}, false, {kind = .Invalid_Response}
	}

	if collected.id != "" {
		delete(found_id^)
		found_id^ = collected.id
		collected.id = ""
	}

	next := collected.next
	collected.next = ""

	if next == "" {
		if found_id^ == "" {
			return true, {}, false, {}
		}

		got, get_error := drive_file_get(client, found_id^, now)
		return true, got, get_error.kind == .None, get_error
	}

	if next == page^ {
		delete(next)
		return true, {}, false, {kind = .Invalid_Response}
	}

	delete(page^)
	page^ = next

	return false, {}, false, {}
}

Drive_Lookup_Page :: struct {
	id, next:  string,
	duplicate: bool,
}

drive_lookup_clear :: proc(page: ^Drive_Lookup_Page) {
	if page == nil {
		return
	}

	delete(page.id)
	delete(page.next)
	page^ = {}
}

Drive_Files_Scan :: struct {
	files:      int,
	seen_files: bool,
	page:       Drive_Lookup_Page,
	capture:    bool,
}

// Counts files and checks page fields. More than DRIVE_PAGE_FILES_MAX files is
// Limit_Exceeded before the extra element or a value tree is built.
drive_files_admit :: proc(body: []u8) -> Error {
	_, error := drive_files_scan(body, false)
	return error
}

drive_lookup_collect :: proc(body: []u8) -> (Drive_Lookup_Page, Error) {
	scan, error := drive_files_scan(body, true)

	if error.kind != .None {
		drive_lookup_clear(&scan.page)
		return {}, error
	}

	return scan.page, {}
}

drive_files_scan :: proc(body: []u8, capture: bool) -> (Drive_Files_Scan, Error) {
	walk, error := json_walk_open(body)

	if error.kind != .None {
		return {}, error
	}

	scan := Drive_Files_Scan {
		capture = capture,
	}
	error = json_walk_object(&walk, drive_files_on_key, &scan)

	if error.kind != .None {
		drive_lookup_clear(&scan.page)
		return {}, error
	}

	if json_walk_end(&walk).kind != .None || !scan.seen_files {
		drive_lookup_clear(&scan.page)
		return {}, {kind = .Invalid_Response}
	}

	return scan, {}
}

drive_files_on_key :: proc(walk: ^Json_Walk, key: string, user: rawptr) -> (consumed: bool, error: Error) {
	scan := cast(^Drive_Files_Scan)user

	switch key {
	case "files":
		scan.seen_files = true
		return true, drive_files_elements(walk, scan)
	case "nextPageToken":
		return true, drive_files_token(walk, scan)
	case "incompleteSearch":
		return true, drive_files_incomplete(walk)
	}

	return false, {}
}

drive_files_elements :: proc(walk: ^Json_Walk, scan: ^Drive_Files_Scan) -> Error {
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
		scan.files += 1

		if scan.files > DRIVE_PAGE_FILES_MAX {
			return {kind = .Limit_Exceeded}
		}

		if scan.capture {
			if scan.files > 1 {
				scan.page.duplicate = true
				return {kind = .Invalid_Response}
			}

			if error := drive_files_one(walk, scan); error.kind != .None {
				return error
			}
		} else if error := json_walk_skip(walk); error.kind != .None {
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

drive_files_one :: proc(walk: ^Json_Walk, scan: ^Drive_Files_Scan) -> Error {
	if walk.token.kind != .Open_Brace {
		return {kind = .Invalid_Response}
	}

	file := Drive_File_Id {
		scan = scan,
	}
	error := json_walk_object(walk, drive_file_on_key, &file)

	if error.kind != .None {
		return error
	}

	if !file.seen_id {
		return {kind = .Invalid_Response}
	}

	return {}
}

Drive_File_Id :: struct {
	scan:    ^Drive_Files_Scan,
	seen_id: bool,
}

drive_file_on_key :: proc(walk: ^Json_Walk, key: string, user: rawptr) -> (consumed: bool, error: Error) {
	file := cast(^Drive_File_Id)user

	if key != "id" {
		return false, {}
	}

	buf: [256]u8
	n, ok := json_string_decode(walk.token.text, nil)

	if walk.token.kind != .String || !ok || n == 0 || n > len(buf) {
		return true, {kind = .Invalid_Response}
	}

	if _, copied := json_string_decode(walk.token.text, buf[:]); !copied {
		return true, {kind = .Invalid_Response}
	}

	id := string(buf[:n])

	if !spreadsheet_id_valid(id) {
		return true, {kind = .Invalid_Response}
	}

	owned, alloc_error := strings.clone(id)

	if alloc_error != nil {
		return true, {kind = .Allocation_Failed}
	}

	delete(file.scan.page.id)
	file.scan.page.id = owned
	file.seen_id = true

	return true, json_walk_pull(walk)
}

drive_files_token :: proc(walk: ^Json_Walk, scan: ^Drive_Files_Scan) -> Error {
	n, ok := json_string_decode(walk.token.text, nil)

	if walk.token.kind != .String || !ok || n > DRIVE_PAGE_TOKEN_BYTES_MAX {
		return {kind = .Invalid_Response}
	}

	if scan.capture && n > 0 {
		buf: [DRIVE_PAGE_TOKEN_BYTES_MAX]u8

		if _, copied := json_string_decode(walk.token.text, buf[:]); !copied {
			return {kind = .Invalid_Response}
		}

		owned, alloc_error := strings.clone(string(buf[:n]))

		if alloc_error != nil {
			return {kind = .Allocation_Failed}
		}

		delete(scan.page.next)
		scan.page.next = owned
	}

	return json_walk_pull(walk)
}

drive_files_incomplete :: proc(walk: ^Json_Walk) -> Error {
	if walk.token.kind != .False {
		return {kind = .Invalid_Response}
	}

	return json_walk_pull(walk)
}
// Google document conversion/OCR is asynchronous; an empty export is retried
// by the durable auxiliary worker rather than uploading the image again.
drive_document_export_text :: proc(client: ^Client, file_id: string, now: i64) -> (network_client.Response, Error) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf("%s/%s/export?mimeType=text%%2Fplain", DRIVE_FILES_URL, file_id)
	defer delete(url)

	return authenticated_request(client, {method = .GET, url = url}, now)
}

DRIVE_PAGE_FILES_MAX :: 1000
DRIVE_LOOKUP_PAGES_MAX :: 16
DRIVE_QUERY_BYTES_MAX :: 65536
DRIVE_PAGE_TOKEN_BYTES_MAX :: 4096
DRIVE_PERMISSION_PAGE_SIZE :: 100
DRIVE_PERMISSION_PAGES_MAX :: 16
DRIVE_PERMISSION_BODY_MAX :: 65536

// Provider parse/clone allocation failures preserve whether an HTTP response
// was already received; this does not authorize any request replay.
google_allocation_error :: proc(effect: network_client.HTTP_Write_Effect, status: int) -> Error {
	return {
		kind = .Allocation_Failed,
		status = status,
		http = {
			kind = .Allocation_Failed,
			allocation = .Out_Of_Memory,
			phase = .Read if effect == .Response_Received else .Admission,
			write_effect = effect,
			status = status,
		},
	}
}

drive_files_page_validate :: proc(document: ^Document, current_token: string) -> Error {
	if document == nil {
		return {kind = .Invalid_Response}
	}

	object, object_valid := document.value.(json.Object)

	if !object_valid {
		return {kind = .Invalid_Response}
	}

	files, files_valid := object["files"].(json.Array)

	if !files_valid {
		return {kind = .Invalid_Response}
	}

	if len(files) > DRIVE_PAGE_FILES_MAX {
		return {kind = .Limit_Exceeded}
	}

	if value, present := object["incompleteSearch"]; present {
		incomplete, valid := value.(json.Boolean)

		if !valid || incomplete {
			return {kind = .Invalid_Response}
		}
	}

	next, next_valid := page_token_next(object)

	if !next_valid || (next != "" && next == current_token) {
		return {kind = .Invalid_Response}
	}

	return {}
}

// An absent nextPageToken is empty; a present one must be a bounded string.
page_token_next :: proc(object: json.Object) -> (next: string, valid: bool) {
	value, present := object["nextPageToken"]

	if !present {
		return "", true
	}

	text, is_string := value.(json.String)

	return string(text), is_string && len(text) <= DRIVE_PAGE_TOKEN_BYTES_MAX
}

drive_public_reader_page :: proc(document: ^Document) -> (bool, string, Error) {
	if document == nil {
		return false, "", {kind = .Invalid_Response}
	}

	object, valid := document.value.(json.Object)
	permissions, array_valid := object["permissions"].(json.Array)

	if !valid || !array_valid || len(permissions) > DRIVE_PERMISSION_PAGE_SIZE {
		return false, "", {kind = .Invalid_Response}
	}

	present := false

	for item in permissions {
		permission, object_valid := item.(json.Object)
		id, id_valid := permission["id"].(json.String)
		kind, kind_valid := permission["type"].(json.String)
		role, role_valid := permission["role"].(json.String)
		deleted, deleted_valid := permission["deleted"].(json.Boolean)
		_, has_deleted := permission["deleted"]
		if !object_valid ||
		   !id_valid ||
		   id == "" ||
		   len(id) > 256 ||
		   !kind_valid ||
		   len(kind) == 0 ||
		   len(kind) > 32 ||
		   !role_valid ||
		   len(role) == 0 ||
		   len(role) > 32 ||
		   (has_deleted && !deleted_valid) {
			return false, "", {kind = .Invalid_Response}
		}

		if !deleted && kind == "anyone" && role == "reader" {
			present = true
		}
	}

	next, next_valid := page_token_next(object)

	if !next_valid {
		return false, "", {kind = .Invalid_Response}
	}

	return present, next, {}
}

// URL backing is exact-sized and owned; the opaque continuation token is
// encoded in place.
drive_permission_url :: proc(file_id, token: string, create: bool) -> ([]u8, Error) {
	if !spreadsheet_id_valid(file_id) || len(token) > DRIVE_PAGE_TOKEN_BYTES_MAX {
		return nil, {kind = .Invalid_Request}
	}

	suffix :=
		"/permissions?pageSize=100&supportsAllDrives=true&" +
		"fields=nextPageToken,permissions(id,type,role,deleted)&pageToken="

	if create {
		suffix = "/permissions?supportsAllDrives=true&fields=id,type,role"
	}

	encoded_size := url_component_size(token)
	storage, allocation_error := make([]u8, len(DRIVE_FILES_URL) + 1 + len(file_id) + len(suffix) + encoded_size)

	if allocation_error != nil {
		return nil, google_allocation_error(.Not_Sent, 0)
	}

	at := copy(storage, DRIVE_FILES_URL)
	storage[at] = '/'
	at += 1
	at += copy(storage[at:], file_id)
	at += copy(storage[at:], suffix)
	at += url_component_write(storage[at:], token)
	assert(at == len(storage))

	return storage, {}
}

drive_permission_request :: proc(
	client: ^Client,
	file_id, token: string,
	now: i64,
	create: bool,
) -> (
	Document,
	int,
	Error,
) {
	url, url_error := drive_permission_url(file_id, token, create)
	if url_error.kind != .None {
		return {}, 0, url_error
	}
	defer delete(url)
	request := network_client.Request {
		method = .GET,
		url    = string(url),
	}
	if create {
		request.method = .POST
		request.body = transmute([]u8)string(`{"role":"reader","type":"anyone"}`)
		request.headers = JSON_HEADERS
	}
	response, error := authenticated_request(client, request, now)
	if error.kind != .None {
		return {}, 0, error
	}
	defer network_client.response_destroy(&response)
	if !quota_error_depth_valid(response.body) {
		return {}, response.status, {kind = .Invalid_Response, status = response.status}
	}
	document, document_error := response_document(response)
	return document, response.status, document_error
}

// At most sixteen GETs; a page that cannot establish absence fails closed.
drive_public_reader_present :: proc(client: ^Client, file_id: string, now: i64) -> (bool, Error) {
	if !spreadsheet_id_valid(file_id) {
		return false, {kind = .Invalid_Request}
	}

	token := ""
	defer delete(token)

	for _ in 0 ..< DRIVE_PERMISSION_PAGES_MAX {
		document, status, error := drive_permission_request(client, file_id, token, now, false)

		if error.kind != .None {
			return false, error
		}

		defer document_destroy(&document)
		present, next, page_error := drive_public_reader_page(&document)

		if page_error.kind != .None {
			return false, page_error
		}

		if present {
			return true, {}
		}

		if next == "" {
			return false, {}
		}

		if next == token {
			return false, {kind = .Invalid_Response}
		}

		owned, allocation_error := strings.clone(next)

		if allocation_error != nil {
			return false, google_allocation_error(.Response_Received, status)
		}

		delete(token)
		token = owned
	}

	return false, {kind = .Invalid_Response}
}

// Exactly one POST. The application owns durable intent and reconciliation.
drive_public_reader_create :: proc(client: ^Client, file_id: string, now: i64) -> Error {
	document, _, error := drive_permission_request(client, file_id, "", now, true)

	if error.kind != .None {
		return error
	}

	defer document_destroy(&document)
	object, valid := document.value.(json.Object)
	id, id_valid := object["id"].(json.String)
	kind, _ := object["type"].(json.String)
	role, _ := object["role"].(json.String)

	if !valid || !id_valid || id == "" || len(id) > 256 || kind != "anyone" || role != "reader" {
		return {kind = .Invalid_Response}
	}

	return {}
}

DRIVE_LIST_DEFAULT_SUFFIX ::
	"&pageSize=1000&supportsAllDrives=true&includeItemsFromAllDrives=true&" +
	"fields=nextPageToken,incompleteSearch," +
	"files(id,name,mimeType,parents,webViewLink,appProperties,trashed)"
DRIVE_LIST_SUFFIX_BYTES_MAX :: 1024

// Bounded listing construction retains the whole allocation until request return.
// suffix is the trusted, already encoded query string after the page token.
drive_list_url :: proc(query, token: string, suffix := DRIVE_LIST_DEFAULT_SUFFIX) -> ([]u8, Error) {
	if len(query) > DRIVE_QUERY_BYTES_MAX ||
	   len(token) > DRIVE_PAGE_TOKEN_BYTES_MAX ||
	   len(suffix) > DRIVE_LIST_SUFFIX_BYTES_MAX {
		return nil, {kind = .Invalid_Request}
	}

	prefix := DRIVE_FILES_URL + "?q="
	middle := "&pageToken="
	size := len(prefix) + url_component_size(query) + len(middle) + url_component_size(token) + len(suffix)
	storage, allocation_error := make([]u8, size)

	if allocation_error != nil {
		return nil, google_allocation_error(.Not_Sent, 0)
	}

	at := copy(storage, prefix)
	at += url_component_write(storage[at:], query)
	at += copy(storage[at:], middle)
	at += url_component_write(storage[at:], token)
	at += copy(storage[at:], suffix)
	assert(at == len(storage))

	return storage, {}
}
