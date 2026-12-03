package google

import async "shared:async"
import network_client "shared:surf"
import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import "core:strconv"
import "core:math"
import "core:sync"

TOKEN_URL :: "https://oauth2.googleapis.com/token"
SHEETS_SCOPE :: "https://www.googleapis.com/auth/spreadsheets"

Error_Kind :: enum {
	None,
	Invalid_Config,
	Invalid_Credentials,
	Invalid_Private_Key,
	Invalid_Time,
	Invalid_Range,
	Invalid_Request,
	Invalid_Response,
	Allocation_Failed,
	Signing_Failed,
	Read_Failed,
	HTTP_Failed,
	Unauthorized,
	Forbidden,
	Rate_Limited,
	API_Failed,
	Limit_Exceeded,
}

Error :: struct {
	retry_hint: Retry_Hint,
	kind:       Error_Kind,
	status:     int,
	http:       network_client.HTTP_Error,
	io:         os.Error,
}

// The callback owns its response exactly as network_client.execute does. It is useful
// for offline tests; production defaults to the native HTTP/TLS implementation.
HTTP_Execute :: proc(
	request: network_client.Request,
	config: network_client.Config,
	allocator: mem.Allocator,
) -> (
	network_client.Response,
	network_client.HTTP_Error,
)

// Optional process-wide observer of Google API requests for application
// metrics. It is called once per authenticated_request that passed the quota
// check, with the tick taken before the access token was obtained and whether
// the request completed with a 2xx response. It runs on the requesting thread
// and must not block.
Request_Observer :: #type proc(started: time.Tick, ok: bool)

request_observer: Request_Observer

// Installs the request observer; nil removes it. Install it before requests start.
request_observer_set :: proc(observer: Request_Observer) {
	sync.atomic_store(&request_observer, observer)
}

request_observe :: proc(started: time.Tick, ok: bool) {
	observer := sync.atomic_load(&request_observer)

	if observer != nil {
		observer(started, ok)
	}
}

Client :: struct {
	// Optional shared gate. Its address must remain stable through client use.
	quota_gate:      ^Quota_Gate,
	// Selects blocked admissions; any Google quota observation advances this gate.
	quota_target:    Quota_Target,
	credentials:     ^Credentials,
	http_config:     network_client.Config,
	execute:         HTTP_Execute,
	// Owned cache. Serialize every client operation and clear this before
	// changing credentials. access_token's borrow ends at the next successful
	// refresh, client_token_clear, or API 401. There is no refresh waiter.
	// nil selects the process heap, which must outlive the client.
	cache_allocator: mem.Allocator,
	access_token:    string,
	expires_at:      i64,
	token_allocator: mem.Allocator,
}

client_clear :: proc(client: ^Client) {
	if client == nil {
		return
	}

	client_token_clear(client)
	client^ = {}
}

client_token_clear :: proc(client: ^Client) {
	if client.token_allocator.procedure != nil {
		crypto.zero_explicit(raw_data(client.access_token), len(client.access_token))
		delete(client.access_token, client.token_allocator)
	}

	client.access_token = ""
	client.expires_at = 0
	client.token_allocator = {}
}

// Borrows the fresh cache, or the bearer just stored. now must not move
// backwards. A miss, cancellation, or failed refresh returns an empty string
// and leaves the previous cache allocated. Errors carry kinds and statuses,
// never server bodies.
access_token :: proc(client: ^Client, now: i64) -> (string, Error) {
	if client == nil || client.credentials == nil {
		return "", {kind = .Invalid_Config}
	}

	if !now_valid(now) {
		return "", {kind = .Invalid_Time}
	}

	if client.access_token != "" && now < client.expires_at - 60 {
		return client.access_token, {}
	}

	body, body_error := access_token_body(client.credentials, now)

	if body_error.kind != .None {
		return "", body_error
	}

	defer {
		crypto.zero_explicit(raw_data(body), len(body))
		delete(body)
	}

	response, he := client_http(
		client,
		{
			method = .POST,
			url = TOKEN_URL,
			headers = []network_client.Header{{"Content-Type", "application/x-www-form-urlencoded"}},
			body = transmute([]u8)body,
		},
	)

	if he.kind != .None {
		return "", {kind = .HTTP_Failed, http = he}
	}

	defer {
		crypto.zero_explicit(raw_data(response.body), len(response.body))
		network_client.response_destroy(&response)
	}

	if response.status != 200 {
		return "", status_error(response.status)
	}

	return access_token_store(client, now, response.body)
}

access_token_body :: proc(credentials: ^Credentials, now: i64) -> (string, Error) {
	body: string
	#partial switch credentials.kind {
	case .Service_Account:
		assertion, ae := service_assertion(credentials, now)
		if ae.kind != .None {
			return "", ae
		}

		defer {
			crypto.zero_explicit(raw_data(assertion), len(assertion))
			delete(assertion)
		}
		escaped := url_component(assertion)
		defer {
			crypto.zero_explicit(raw_data(escaped), len(escaped))
			delete(escaped)
		}
		body = fmt.aprintf(
			"grant_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Agrant-type%%3Ajwt-bearer&assertion=%s",
			escaped,
		)
	case .Refresh_Token:
		if credentials.client_id == "" || credentials.client_secret == "" || credentials.refresh_token == "" {
			return "", {kind = .Invalid_Credentials}
		}

		id, secret, refresh :=
			url_component(credentials.client_id),
			url_component(credentials.client_secret),
			url_component(credentials.refresh_token)
		defer {
			delete(id)
			crypto.zero_explicit(raw_data(secret), len(secret))
			delete(secret)
			crypto.zero_explicit(raw_data(refresh), len(refresh))
			delete(refresh)
		}
		body = fmt.aprintf(
			"grant_type=refresh_token&client_id=%s&client_secret=%s&refresh_token=%s",
			id,
			secret,
			refresh,
		)
	case:
		return "", {kind = .Invalid_Credentials}
	}

	return body, {}
}

access_token_store :: proc(client: ^Client, now: i64, data: []u8) -> (string, Error) {
	if len(data) > 65536 {
		return "", {kind = .Invalid_Response}
	}

	value, je := decode_json(data)

	if je != .None {
		return "", {kind = .Invalid_Response}
	}

	defer json.destroy_value(value)
	object, object_ok := value.(json.Object)

	if !object_ok {
		return "", {kind = .Invalid_Response}
	}

	token, token_ok := object["access_token"].(json.String)

	defer if token_ok {
		crypto.zero_explicit(raw_data(token), len(token))
	}

	token_type, type_ok := object["token_type"].(json.String)
	lifetime, lifetime_ok := object["expires_in"].(json.Integer)
	if !token_ok ||
	   !bearer_valid(token) ||
	   !type_ok ||
	   !strings.equal_fold(token_type, "Bearer") ||
	   !lifetime_ok ||
	   lifetime <= 0 ||
	   lifetime > 86400 {
		return "", {kind = .Invalid_Response}
	}

	allocator := client.cache_allocator

	if allocator.procedure == nil {
		allocator = runtime.heap_allocator()
	}

	owned, allocation_error := strings.clone(token, allocator)

	if allocation_error != nil {
		return "", {kind = .Allocation_Failed}
	}

	client_token_clear(client)
	client.access_token, client.expires_at, client.token_allocator = owned, now + lifetime, allocator

	return client.access_token, {}
}

// Writes are not replayed, including 401, cancellation, transport failure,
// a transient hint, and an unknown write effect. Reconcile an ambiguous
// mutation before any caller-chosen retry.
authenticated_request :: proc(client: ^Client, request: network_client.Request, now: i64) -> (network_client.Response, Error) {
	if error := quota_request_check(client, request.url, now); error.kind != .None {
		return {}, error
	}

	started := time.tick_now()
	succeeded := false
	defer request_observe(started, succeeded)
	token, ae := access_token(client, now)

	if ae.kind != .None {
		return {}, ae
	}

	if !bearer_valid(token) {
		return {}, {kind = .Invalid_Credentials}
	}

	if len(request.headers) > 0 && raw_data(request.headers) == nil {
		return {}, {kind = .Invalid_Request}
	}

	authorization_name := "authorization"

	for header in request.headers {
		if len(header.name) != len(authorization_name) {
			continue
		}

		matches_authorization := true

		for index in 0 ..< len(header.name) {
			c := header.name[index]

			if c >= 'A' && c <= 'Z' {
				c += 'a' - 'A'
			}

			if c != authorization_name[index] {
				matches_authorization = false
				break
			}
		}

		if matches_authorization {
			return {}, {kind = .Invalid_Request}
		}
	}

	// HTTP/1.1 request_validate_profile keeps five slots (MAX_HEADERS - 5); this client adds Authorization.
	HTTP1_RESERVED_HEADER_SLOTS :: 5
	AUTHORIZATION_HEADER_SLOTS :: 1
	if len(request.headers) + AUTHORIZATION_HEADER_SLOTS > async.HTTP_MAX_HEADERS - HTTP1_RESERVED_HEADER_SLOTS {
		return {}, {kind = .Invalid_Request}
	}

	authorization, allocation_error := make([]u8, 7 + len(token))

	if allocation_error != nil {
		return {}, google_allocation_error(.Not_Sent, 0)
	}

	defer {
		crypto.zero_explicit(raw_data(authorization), len(authorization))
		delete(authorization)
	}

	copy(authorization[:7], "Bearer ")
	copy(authorization[7:], token)
	headers, headers_error := make([]network_client.Header, len(request.headers) + 1)

	if headers_error != nil {
		return {}, google_allocation_error(.Not_Sent, 0)
	}

	defer delete(headers)

	copy(headers, request.headers)
	headers[len(request.headers)] = {"Authorization", string(authorization)}

	authenticated := request
	authenticated.headers = headers

	response, he := client_http(client, authenticated)

	if he.kind != .None {
		return {}, {kind = .HTTP_Failed, http = he}
	}

	if response.status < 200 || response.status >= 300 {
		err := quota_response_error(client, response.status, response.body, now, started)

		if response.status == 401 {
			client_token_clear(client)
		}

		network_client.response_destroy(&response)
		return {}, err
	}

	succeeded = true

	return response, {}
}

client_http :: proc(client: ^Client, request: network_client.Request) -> (network_client.Response, network_client.HTTP_Error) {
	config := client.http_config
	// Never forward credentials or bearer tokens through a redirect.
	config.max_redirects, config.allow_http = 0, false

	if client.execute != nil {
		return client.execute(request, config, context.allocator)
	}

	return network_client.execute(request, config)
}

status_error :: proc(status: int) -> Error {
	kind: Error_Kind = .API_Failed

	switch status {
	case 401:
		kind = .Unauthorized
	case 403:
		kind = .Forbidden
	case 429:
		kind = .Rate_Limited
	}

	return {kind = kind, status = status}
}

// now is epoch seconds, leaving room for the longest token lifetime.
now_valid :: proc(now: i64) -> bool {
	return now >= 0 && now <= max(i64) - 86400
}

bearer_valid :: proc(token: string) -> bool {
	if len(token) == 0 || len(token) > 8192 {
		return false
	}

	for c in token {
		if c < 33 || c > 126 {
			return false
		}
	}

	return true
}

// RFC3986 component encoding works for URL path/query components and form
// values. Space is encoded as %20 and '+' never acquires form-space semantics.
// The result is exact-sized and owned, so no intermediate copy of a secret exists.
url_component :: proc(text: string) -> string {
	buffer := make([]u8, url_component_size(text))
	url_component_write(buffer, text)

	return string(buffer)
}

url_unreserved :: proc(c: u8) -> bool {
	return is_alphanumeric(c) || c == '-' || c == '_' || c == '.' || c == '~'
}

url_component_size :: proc(text: string) -> int {
	size := 0

	for c in transmute([]u8)text {
		size += 1 if url_unreserved(c) else 3
	}

	return size
}

// Encodes without allocating, including zero bytes and non-ASCII bytes.
url_component_write :: proc(destination: []u8, text: string) -> int {
	assert(len(destination) >= url_component_size(text))
	hex := "0123456789ABCDEF"
	at := 0

	for c in transmute([]u8)text {
		if url_unreserved(c) {
			destination[at] = c
			at += 1
		} else {
			destination[at], destination[at + 1], destination[at + 2] = '%', hex[c >> 4], hex[c & 15]
			at += 3
		}
	}

	return at
}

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

		if token.kind == .EOF && (token_error == .None || token_error == .EOF) {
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

Quota_Target :: enum {
	Sheets,
	All,
}

// The caller owns this stable cell and chooses the cooldown policy. A gate does
// not serialize Client's token cache, schedule retries, or retain request data.
Quota_Gate :: struct {
	mutex:      sync.Mutex,
	until_s:    i64,
	cooldown_s: i64,
}

quota_gate_init :: proc(gate: ^Quota_Gate, cooldown_s: i64) -> Error {
	if gate == nil || cooldown_s < 1 || cooldown_s > 86400 {
		return {kind = .Invalid_Config}
	}

	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)

	if gate.cooldown_s != 0 {
		return {kind = .Invalid_Config}
	}

	gate.cooldown_s = cooldown_s

	return {}
}

// The gate a client shares with its peers; nil for a nil client or no gate.
quota_client_gate :: proc(client: ^Client) -> ^Quota_Gate {
	if client == nil {
		return nil
	}

	return client.quota_gate
}

quota_gate_blocked :: proc(gate: ^Quota_Gate, now_s: i64) -> bool {
	if gate == nil || now_s < 0 {
		return false
	}

	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)

	return now_s < gate.until_s
}

quota_gate_mark :: proc(gate: ^Quota_Gate, now_s: i64) -> Error {
	if gate == nil {
		return {kind = .Invalid_Config}
	}

	if now_s < 0 {
		return {kind = .Invalid_Time}
	}

	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)

	if gate.cooldown_s < 1 || gate.cooldown_s > 86400 {
		return {kind = .Invalid_Config}
	}

	until := max(i64)

	if now_s <= max(i64) - gate.cooldown_s {
		until = now_s + gate.cooldown_s
	}

	gate.until_s = max(gate.until_s, until)

	return {}
}

quota_request_check :: proc(client: ^Client, url: string, now: i64) -> Error {
	if !now_valid(now) {
		return {kind = .Invalid_Time}
	}

	if client == nil {
		return {kind = .Invalid_Config}
	}

	if client.quota_target != .Sheets && client.quota_target != .All {
		return {kind = .Invalid_Config}
	}

	gate := client.quota_gate

	if gate == nil {
		return {}
	}

	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)

	if gate.cooldown_s < 1 || gate.cooldown_s > 86400 {
		return {kind = .Invalid_Config}
	}

	applies := client.quota_target == .All || strings.has_prefix(url, SHEETS_URL)

	if applies && now < gate.until_s {
		return {kind = .Rate_Limited, status = 429}
	}

	return {}
}

quota_response_error :: proc(client: ^Client, status: int, body: []u8, now: i64, started: time.Tick) -> Error {
	error := status_error(status)
	error.retry_hint = retry_response_hint(body)
	gate := client.quota_gate if client != nil else nil
	// Provider observations share the gate; target selects admissions, not evidence.
	if gate != nil && error.retry_hint == .Quota && now_valid(now) {
		elapsed := clamp(i64(time.tick_since(started) / time.Second), 0, 86400)
		mark_error := quota_gate_mark(gate, now + elapsed)

		if mark_error.kind == .None {
			error.kind = .Rate_Limited
		}
	}

	return error
}

Retry_Hint :: enum {
	None,
	Transient,
	Quota,
}
MAX_ERROR_BODY_BYTES :: 65536
MAX_ERROR_JSON_DEPTH :: 16

// Hints classify provider evidence; callers decide whether an operation is safe
// to retry. A hint never authorizes replay of an ambiguous mutation.
retry_message_hint :: proc(message: string) -> Retry_Hint {
	if len(message) > MAX_ERROR_BODY_BYTES {
		return .None
	}

	lower: [MAX_ERROR_BODY_BYTES]u8 = ---

	for byte, index in transmute([]u8)message {
		lower[index] = byte

		if is_upper(byte) {
			lower[index] += 'a' - 'A'
		}
	}

	text := string(lower[:len(message)])

	if strings.contains(text, "exhausted") || strings.contains(text, "quota") {
		return .Quota
	}

	for marker in ([]string {
			"internal error",
			"backend error",
			"currently unavailable",
			"rate limit",
			"timeout",
			"timedout",
			"time out",
			"timed out",
		}) {
		if strings.contains(text, marker) {
			return .Transient
		}
	}

	return .None
}

quota_error_depth_valid :: proc(body: []u8) -> bool {
	if len(body) == 0 || len(body) > MAX_ERROR_BODY_BYTES {
		return false
	}

	tokens := json.make_tokenizer(string(body), .JSON, true)
	depth := 0

	for _ in 0 ..= len(body) {
		token, error := json.get_token(&tokens)

		if token.kind == .EOF {
			return depth == 0 && (error == .None || error == .EOF)
		}

		if error != .None {
			return false
		}

		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		}

		if depth < 0 || depth > MAX_ERROR_JSON_DEPTH {
			return false
		}
	}

	return false
}

retry_response_hint :: proc(body: []u8) -> Retry_Hint {
	if !quota_error_depth_valid(body) {
		return .None
	}

	value, error := decode_json(body)
	defer json.destroy_value(value)

	if error != .None {
		return .None
	}

	object, valid := value.(json.Object)

	if !valid {
		return .None
	}

	detail, valid_detail := object["error"].(json.Object)

	if !valid_detail {
		return .None
	}

	message, valid_message := detail["message"].(json.String)

	if !valid_message {
		return .None
	}

	return retry_message_hint(string(message))
}
