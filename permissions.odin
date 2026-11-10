package google

import http "../http"
import surf "../surf"
import "core:encoding/json"
import "core:strings"

DRIVE_PAGE_FILES_MAX :: 1000
DRIVE_QUERY_BYTES_MAX :: 65536
DRIVE_PAGE_TOKEN_BYTES_MAX :: 4096
DRIVE_PERMISSION_PAGE_SIZE :: 100
DRIVE_PERMISSION_PAGES_MAX :: 16
DRIVE_PERMISSION_BODY_MAX :: 65536

// Provider parse/clone allocation failures preserve whether an HTTP response
// was already received; this does not authorize any request replay.
google_allocation_error :: proc(effect: surf.HTTP_Write_Effect, status: int) -> Error {
	return {kind = .Allocation_Failed, status = status, http = {
		kind = .Allocation_Failed, allocation = .Out_Of_Memory,
		phase = .Read if effect == .Response_Received else .Admission,
		write_effect = effect, status = status}}
}

drive_files_page_validate :: proc(document: ^Document, current_token: string) -> Error {
	if document == nil {return {kind = .Invalid_Response}}
	object, object_valid := document.value.(json.Object)
	if !object_valid {return {kind = .Invalid_Response}}
	files, files_valid := object["files"].(json.Array)
	if !files_valid || len(files) > DRIVE_PAGE_FILES_MAX {return {kind = .Invalid_Response}}
	if value, present := object["incompleteSearch"]; present {
		incomplete, valid := value.(json.Boolean)
		if !valid || incomplete {return {kind = .Invalid_Response}}
	}
	if value, present := object["nextPageToken"]; present {
		next, valid := value.(json.String)
		if !valid || len(next) > DRIVE_PAGE_TOKEN_BYTES_MAX ||
		   (next != "" && string(next) == current_token) {return {kind = .Invalid_Response}}
	}
	return {}
}

drive_public_reader_page :: proc(document: ^Document) -> (bool, string, Error) {
	if document == nil {return false, "", {kind = .Invalid_Response}}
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
		if !object_valid || !id_valid || id == "" || len(id) > 256 || !kind_valid ||
		   len(kind) == 0 || len(kind) > 32 || !role_valid || len(role) == 0 || len(role) > 32 ||
		   (has_deleted && !deleted_valid) {return false, "", {kind = .Invalid_Response}}
		if !deleted && kind == "anyone" && role == "reader" {present = true}
	}
	next, next_valid := object["nextPageToken"].(json.String)
	_, has_next := object["nextPageToken"]
	if has_next && (!next_valid || len(next) > DRIVE_PAGE_TOKEN_BYTES_MAX) {
		return false, "", {kind = .Invalid_Response}
	}
	return present, string(next), {}
}

// URL backing is exact-sized and owned. Opaque continuation bytes are encoded
// without extra allocations, including zero bytes and non-ASCII bytes.
drive_permission_url :: proc(file_id, token: string, create: bool) -> ([]u8, Error) {
	if !spreadsheet_id_valid(file_id) || len(token) > DRIVE_PAGE_TOKEN_BYTES_MAX {
		return nil, {kind = .Invalid_Request}
	}
	suffix := "/permissions?pageSize=100&supportsAllDrives=true&"+
		"fields=nextPageToken,permissions(id,type,role,deleted)&pageToken="
	if create {suffix = "/permissions?supportsAllDrives=true&fields=id,type,role"}
	encoded_size := drive_component_size(token)
	storage, allocation_error := make([]u8,
		len(DRIVE_FILES_URL)+1+len(file_id)+len(suffix)+encoded_size)
	if allocation_error != nil {return nil, google_allocation_error(.Not_Sent, 0)}
	at := copy(storage, DRIVE_FILES_URL)
	storage[at] = '/'; at += 1
	at += copy(storage[at:], file_id)
	at += copy(storage[at:], suffix)
	at += drive_component_write(storage[at:], token)
	assert(at == len(storage))
	return storage, {}
}

drive_permission_unreserved :: proc(byte: u8) -> bool {
	return byte >= 'a' && byte <= 'z' || byte >= 'A' && byte <= 'Z' ||
		byte >= '0' && byte <= '9' || byte == '-' || byte == '_' || byte == '.' || byte == '~'
}

drive_permission_request :: proc(client: ^Client, file_id, token: string,
	now: i64, create: bool,
) -> (Document, int, Error) {
	url, url_error := drive_permission_url(file_id, token, create)
	if url_error.kind != .None {return {}, 0, url_error}
	defer delete(url)
	request := http.Request{method = .GET, url = string(url)}
	if create {
		request.method = .POST
		request.body = transmute([]u8)string(`{"role":"reader","type":"anyone"}`)
		request.headers = []http.Header{{"Content-Type", "application/json"}}
	}
	response, error := authenticated_request(client, request, now)
	if error.kind != .None {return {}, 0, error}
	defer surf.response_destroy(&response)
	// Reuse the allocation-free 64KiB/16-level JSON structure preflight.
	if !quota_error_depth_valid(response.body) {
		return {}, response.status, {kind = .Invalid_Response, status = response.status}
	}
	value, parse_error := decode_json(response.body)
	if parse_error != .None {
		json.destroy_value(value)
		if parse_error == .Out_Of_Memory {
			return {}, response.status, google_allocation_error(.Response_Received, response.status)
		}
		return {}, response.status, {kind = .Invalid_Response, status = response.status}
	}
	return {value = value, allocator = context.allocator}, response.status, {}
}

// At most sixteen GETs; a page that cannot establish absence fails closed.
drive_public_reader_present :: proc(client: ^Client, file_id: string,
	now: i64,
) -> (bool, Error) {
	if !spreadsheet_id_valid(file_id) {return false, {kind = .Invalid_Request}}
	token := ""
	defer {delete(token)}
	for _ in 0..<DRIVE_PERMISSION_PAGES_MAX {
		document, status, error := drive_permission_request(client, file_id, token, now, false)
		if error.kind != .None {return false, error}
		defer document_destroy(&document)
		present, next, page_error := drive_public_reader_page(&document)
		if page_error.kind != .None {return false, page_error}
		if present {return true, {}}
		if next == "" {return false, {}}
		if next == token {return false, {kind = .Invalid_Response}}
		owned, allocation_error := strings.clone(next)
		if allocation_error != nil {return false, google_allocation_error(.Response_Received, status)}
		delete(token)
		token = owned
	}
	return false, {kind = .Invalid_Response}
}

// Exactly one POST. The application owns durable intent and reconciliation.
drive_public_reader_create :: proc(client: ^Client, file_id: string, now: i64) -> Error {
	document, _, error := drive_permission_request(client, file_id, "", now, true)
	if error.kind != .None {return error}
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

// Bounded listing construction retains the whole allocation until request return.
drive_list_url :: proc(query, token: string) -> ([]u8, Error) {
	if len(query) > DRIVE_QUERY_BYTES_MAX || len(token) > DRIVE_PAGE_TOKEN_BYTES_MAX {
		return nil, {kind = .Invalid_Request}
	}
	prefix := DRIVE_FILES_URL+"?q="
	middle := "&pageToken="
	suffix := "&pageSize=1000&supportsAllDrives=true&includeItemsFromAllDrives=true&"+
		"fields=nextPageToken,incompleteSearch,"+
		"files(id,name,mimeType,parents,webViewLink,appProperties,trashed)"
	size := len(prefix)+drive_component_size(query)+len(middle)+
		drive_component_size(token)+len(suffix)
	storage, allocation_error := make([]u8, size)
	if allocation_error != nil {return nil, google_allocation_error(.Not_Sent, 0)}
	at := copy(storage, prefix)
	at += drive_component_write(storage[at:], query)
	at += copy(storage[at:], middle)
	at += drive_component_write(storage[at:], token)
	at += copy(storage[at:], suffix)
	assert(at == len(storage))
	return storage, {}
}

drive_component_size :: proc(text: string) -> int {
	assert(len(text) <= DRIVE_QUERY_BYTES_MAX)
	size := 0
	for byte in transmute([]u8)text {
		size += 1 if drive_permission_unreserved(byte) else 3
	}
	return size
}

drive_component_write :: proc(destination: []u8, text: string) -> int {
	assert(len(destination) >= drive_component_size(text))
	hex := "0123456789ABCDEF"
	at := 0
	for byte in transmute([]u8)text {
		if drive_permission_unreserved(byte) {destination[at] = byte; at += 1}
		else {
			destination[at], destination[at+1], destination[at+2] = '%', hex[byte>>4], hex[byte&15]
			at += 3
		}
	}
	return at
}
