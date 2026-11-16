package google

import http "../http"
import network_client "../surf"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import surf "../surf"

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
drive_files_list :: proc(
	client: ^Client,
	query: string,
	now: i64,
	page_token := "",
) -> (
	Document,
	Error,
) {
	url, url_error := drive_list_url(query, page_token)
	if url_error.kind != .None {return {}, url_error}
	defer delete(url)
	document, error := sheets_request(client, {method = .GET, url = string(url)}, now)
	if error.kind != .None {return document, error}
	if page_error := drive_files_page_validate(&document, page_token); page_error.kind != .None {
		document_destroy(&document)
		return {}, page_error
	}
	return document, {}
}

drive_file_get :: proc(
	client: ^Client,
	file_id: string,
	now: i64,
) -> (
	Document,
	Error,
) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf(
		"%s/%s?supportsAllDrives=true&" +
		"fields=id,name,mimeType,parents,webViewLink,appProperties,trashed",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)
	return sheets_request(client, {method = .GET, url = url}, now)
}

// Owns the returned HTTP response, including binary body; use response_destroy.
drive_file_download :: proc(
	client: ^Client,
	file_id: string,
	now: i64,
) -> (
	network_client.Response,
	Error,
) {
	if !spreadsheet_id_valid(file_id) {
		return {}, {kind = .Invalid_Request}
	}

	url := fmt.aprintf(
		"%s/%s?alt=media&supportsAllDrives=true",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)
	return authenticated_request(
		client,
		{method = .GET, url = url},
		now,
	)
}

drive_file_create :: proc(
	client: ^Client,
	metadata: Drive_Metadata,
	now: i64,
) -> (
	Document,
	Error,
) {
	if metadata.name == "" {
		return {}, {kind = .Invalid_Request}
	}

	body, je := json.marshal(metadata)
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(body)
	return sheets_request(
		client,
		{
			method = .POST,
			url = DRIVE_FILES_URL +
			"?supportsAllDrives=true&fields=id,name,webViewLink,appProperties",
			headers = []http.Header {
				{"Content-Type", "application/json"},
			},
			body = body,
		},
		now,
	)
}

drive_folder_create :: proc(
	client: ^Client,
	name, parent_id: string,
	now: i64,
) -> (
	Document,
	Error,
) {
	if !spreadsheet_id_valid(parent_id) {
		return {}, {kind = .Invalid_Request}
	}

	return drive_file_create(
		client,
		{
			name = name,
			mimeType = DRIVE_FOLDER_MIME,
			parents = []string{parent_id},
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
	content_mime:string="",
) -> (
	Document,
	Error,
) {
	if metadata.name == "" ||
	   metadata.mimeType == "" ||
	   len(content) == 0 {
		return {}, {kind = .Invalid_Request}
	}

	encoded, je := json.marshal(metadata)
	if je != nil {
		return {}, {kind = .Invalid_Request}
	}

	defer delete(encoded)
	boundary := "bot_mesa_drive_multipart_boundary"
	// Prevent uploaded bytes from terminating a MIME part, including PDFs.
	for strings.contains(cast(string)content, boundary) ||
	    strings.contains(cast(string)encoded, boundary) {
		grown := fmt.aprintf("%s_", boundary)
		if boundary != "bot_mesa_drive_multipart_boundary" {
			delete(boundary)
		}

		boundary = grown
	}
	defer {
		if boundary != "bot_mesa_drive_multipart_boundary" {
			delete(boundary)
		}
	}
	body := fmt.aprintf(
		"--%s\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n%s\r\n" +
		"--%s\r\nContent-Type: %s\r\n\r\n%s\r\n--%s--\r\n",
		boundary,
		encoded,
		boundary,
		content_mime=="" ? metadata.mimeType : content_mime,
		content,
		boundary,
	)
	defer delete(body)
	content_type := fmt.aprintf(
		"multipart/related; boundary=%s",
		boundary,
	)
	defer delete(content_type)
	return sheets_request(
		client,
		{
			method = .POST,
			url = "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&" +
			      "supportsAllDrives=true&fields=id,name,webViewLink,appProperties",
			headers = []http.Header{{"Content-Type", content_type}},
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
	   (remove_parent != "" &&
			   !spreadsheet_id_valid(remove_parent)) {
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
	url := fmt.aprintf(
		"%s/%s?supportsAllDrives=true&fields=id,name,parents,webViewLink,appProperties",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)
	parents := ""
	if add_parent != "" {
		parents = fmt.aprintf("&addParents=%s", add_parent)
	}

	defer delete(parents)
	removed := ""
	if remove_parent != "" {
		removed = fmt.aprintf("&removeParents=%s", remove_parent)
	}

	defer delete(removed)
	full_url := fmt.aprintf("%s%s%s", url, parents, removed)
	defer delete(full_url)
	return sheets_request(
		client,
		{
			method = .PATCH,
			url = full_url,
			headers = []http.Header {
				{"Content-Type", "application/json"},
			},
			body = body,
		},
		now,
	)
}

// Trashing is reversible and idempotent. A cancellation journal can safely
// retry this PATCH after losing the HTTP response.
drive_file_trash :: proc(
	client: ^Client,
	file_id: string,
	now: i64,
	is_trashed := true,
) -> (
	Document,
	Error,
) {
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
	url := fmt.aprintf(
		"%s/%s?supportsAllDrives=true&fields=id,trashed",
		DRIVE_FILES_URL,
		file_id,
	)
	defer delete(url)
	return sheets_request(
		client,
		{
			method = .PATCH,
			url = url,
			headers = []http.Header {
				{"Content-Type", "application/json"},
			},
			body = body,
		},
		now,
	)
}

drive_file_copy :: proc(
	client: ^Client,
	file_id: string,
	metadata: Drive_Metadata,
	now: i64,
) -> (
	Document,
	Error,
) {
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
	return sheets_request(
		client,
		{
			method = .POST,
			url = url,
			headers = []http.Header {
				{"Content-Type", "application/json"},
			},
			body = body,
		},
		now,
	)
}

// Reconcile a potentially successful POST across every result page. Duplicate
// markers fail closed; selecting an arbitrary duplicate hides inventory loss.
drive_operation_lookup :: proc(
	client: ^Client,
	operation_key: string,
	now: i64,
) -> (
	Document,
	bool,
	Error,
) {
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
	for _ in 0 ..< 1000 {
		document, err := drive_files_list(client, query, now, page)
		if err.kind != .None {
			return {}, false, err
		}

		object := document.value.(json.Object)
		files, valid := object["files"].(json.Array)
		if !valid {
			document_destroy(&document)
			return {}, false, {kind = .Invalid_Response}
		}

		selection_error := drive_operation_select(files, &found_id)
		if selection_error.kind != .None {
			document_destroy(&document)
			return {}, false, selection_error
		}
		next, _ := object["nextPageToken"].(string)
		if next == "" {
			document_destroy(&document)
			if found_id == "" {
				return {}, false, {}
			}

			result, get_error := drive_file_get(
				client,
				found_id,
				now,
			)
			return result, get_error.kind == .None, get_error
		}

		if next == page {
			document_destroy(&document)
			return {}, false, {kind = .Invalid_Response}
		}

		delete(page)
		page = strings.clone(next)
		document_destroy(&document)
	}
	return {}, false, {kind = .Invalid_Response}
}

drive_operation_select :: proc(files: json.Array, found_id: ^string) -> Error {
	for file in files {
		entry, is_object := file.(json.Object)
		id, is_id := entry["id"].(string)
		if !is_object ||
		   !is_id ||
		   !spreadsheet_id_valid(id) ||
		   found_id^ != "" {
			return {kind = .Invalid_Response}
		}

		owned, allocation_error := strings.clone(id)
		if allocation_error != nil {return {kind = .Allocation_Failed}}
		found_id^ = owned
	}
	return {}
}

// Google document conversion/OCR is asynchronous; an empty export is retried
// by the durable auxiliary worker rather than uploading the image again.
drive_document_export_text :: proc(
	client: ^Client, file_id: string, now: i64,
) -> (network_client.Response, Error) {
	if !spreadsheet_id_valid(file_id){return {},{kind=.Invalid_Request}}
	url := fmt.aprintf("%s/%s/export?mimeType=text%%2Fplain", DRIVE_FILES_URL, file_id)
	defer delete(url)
	return authenticated_request(client,{method=.GET,url=url},now)
}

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
