package google

import files "../files"
import "core:crypto"
import "core:crypto/rsa"
import "core:crypto/x509"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/pem"
import "core:fmt"
import "core:mem"
import "core:strings"

Credential_Kind :: enum {
	Unconfigured,
	Service_Account,
	Refresh_Token,
}

Credentials :: struct {
	kind:                                    Credential_Kind,
	scope:                                   string,
	client_email, private_key_id:            string,
	client_id, client_secret, refresh_token: string,
	signing_key:                             rsa.Private_Key,
	signing_key_size:                        int,
	allocator:                               mem.Allocator,
}

credentials_clear :: proc(credentials: ^Credentials) {
	if credentials == nil {
		return
	}

	if credentials.allocator.procedure != nil {
		for text in ([?]string {
				credentials.client_email,
				credentials.scope,
				credentials.private_key_id,
				credentials.client_id,
				credentials.client_secret,
				credentials.refresh_token,
			}) {
			crypto.zero_explicit(raw_data(text), len(text))
			delete(text, credentials.allocator)
		}
	}

	rsa.private_key_clear(&credentials.signing_key)
	credentials^ = {}
}

// Parse the existing GOOGLE_CREDENTIALS JSON format. No credential-controlled
// URL is followed: service assertions always target Google's token endpoint.
// Caller retains and must erase the input JSON; this owns only copied fields.
credentials_service_account :: proc(
	credentials: ^Credentials,
	data: []u8,
) -> Error {
	if credentials == nil || len(data) == 0 || len(data) > 65536 {
		return {kind = .Invalid_Credentials}
	}

	value, je := decode_json(data)
	if je != .None {
		return {kind = .Invalid_Credentials}
	}

	defer json.destroy_value(value)
	object, ok := value.(json.Object)
	if !ok {
		return {kind = .Invalid_Credentials}
	}

	key, key_ok := object["private_key"].(json.String)
	defer if key_ok {
		crypto.zero_explicit(raw_data(key), len(key))
	}

	kind, _ := object["type"].(json.String)
	email, email_ok := object["client_email"].(json.String)
	id, _ := object["private_key_id"].(json.String)
	token_uri, uri_present := object["token_uri"]
	if uri_present {
		uri, uri_ok := token_uri.(json.String)
		if !uri_ok || uri != TOKEN_URL {
			return {kind = .Invalid_Credentials}
		}
	}

	if kind != "service_account" ||
	   !email_ok ||
	   !credential_text_valid(email) ||
	   !key_ok ||
	   key == "" {
		return {kind = .Invalid_Credentials}
	}

	next := Credentials {
		kind      = .Service_Account,
		allocator = context.allocator,
	}
	defer credentials_clear(&next)
	if err := service_key_decode(&next.signing_key, key);
	   err.kind != .None {
		return err
	}

	next.signing_key_size = rsa.private_key_size(&next.signing_key)
	if error := credential_fields_clone({
		{&next.client_email, email}, {&next.private_key_id, id},
	}, next.allocator); error.kind != .None {return error}
	credentials_clear(credentials)
	credentials^ = next
	next = {}
	return {}
}

credentials_service_account_file :: proc(
	credentials: ^Credentials,
	path: string,
) -> Error {
	data, read_error := files.read_limited(path, 65536, erase_on_failure = true)
	if read_error.kind != .None {
		if read_error.kind == .Limit_Exceeded {
			return {kind = .Invalid_Credentials}
		}
		if read_error.kind == .Allocation_Failed {
			return {kind = .Allocation_Failed}
		}
		return {kind = .Read_Failed, io = read_error.io}
	}
	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	return credentials_service_account(credentials, data)
}

// Reuse the existing DRIVE_CLIENT_ID/SECRET/REFRESH_TOKEN values. Interactive
// user consent is not part of the server's token refresh operation.
credentials_refresh_token :: proc(
	credentials: ^Credentials,
	client_id, client_secret, refresh_token: string,
) -> Error {
	if credentials == nil ||
	   !credential_text_valid(client_id) ||
	   !credential_text_valid(client_secret) ||
	   !credential_text_valid(refresh_token) {
		return {kind = .Invalid_Credentials}
	}

	next := Credentials {
		kind          = .Refresh_Token,
		allocator     = context.allocator,
	}
	defer credentials_clear(&next)
	if error := credential_fields_clone({
		{&next.client_id, client_id},
		{&next.client_secret, client_secret},
		{&next.refresh_token, refresh_token},
	}, next.allocator); error.kind != .None {return error}
	credentials_clear(credentials)
	credentials^ = next
	next = {}
	return {}
}

Credential_Field :: struct {destination: ^string, source: string}

// On failure the temporary Credentials owner erases fields already copied.
credential_fields_clone :: proc(fields: []Credential_Field, allocator: mem.Allocator) -> Error {
	assert(len(fields) <= 3)
	for field in fields {
		owned, allocation_error := strings.clone(field.source, allocator)
		if allocation_error != nil {return {kind = .Allocation_Failed}}
		field.destination^ = owned
	}
	return {}
}

// Returns an owned short-lived RS256 assertion. Erase/delete it after exchange.
service_assertion :: proc(
	credentials: ^Credentials,
	now: i64,
) -> (
	string,
	Error,
) {
	if credentials == nil ||
	   credentials.kind != .Service_Account ||
	   !credential_text_valid(credentials.client_email) {
		return "", {kind = .Invalid_Credentials}
	}

	if now < 0 || now > max(i64) - 3600 {
		return "", {kind = .Invalid_Time}
	}

	key_size := credentials.signing_key_size
	if key_size < 256 || key_size > 512 {
		return "", {kind = .Invalid_Private_Key}
	}

	header, he := json.marshal(struct {
		alg, typ: string,
		kid:      string `json:"kid,omitempty"`,
	}{"RS256", "JWT", credentials.private_key_id})

	if he != nil {
		return "", {kind = .Allocation_Failed}
	}

	defer delete(header)
	claims, ce := json.marshal(struct {
		iss, scope, aud: string,
		iat, exp:        i64,
	} {
		credentials.client_email,
		credentials.scope=="" ? SHEETS_SCOPE : credentials.scope,
		TOKEN_URL,
		now,
		now + 3600,
	})
	if ce != nil {
		return "", {kind = .Allocation_Failed}
	}

	defer delete(claims)
	return service_assertion_sign(credentials, key_size, header, claims)
}

service_assertion_sign :: proc(
	credentials: ^Credentials,
	key_size: int,
	header, claims: []u8,
) -> (string, Error) {
	assert(key_size >= 256 && key_size <= 512)
	header64 := base64.encode(
		header,
		base64.ENC_URL_TABLE,
		options = {.No_Padding},
	)
	defer delete(header64)
	claims64 := base64.encode(
		claims,
		base64.ENC_URL_TABLE,
		options = {.No_Padding},
	)
	defer delete(claims64)
	unsigned := fmt.aprintf("%s.%s", header64, claims64)
	defer delete(unsigned)
	signature: [512]u8
	if !rsa.sign_pkcs1(
		&credentials.signing_key,
		.SHA256,
		transmute([]u8)unsigned,
		signature[:key_size],
	) {
		return "", {kind = .Signing_Failed}
	}

	signature64 := base64.encode(
		signature[:key_size],
		base64.ENC_URL_TABLE,
		options = {.No_Padding},
	)
	defer delete(signature64)
	return fmt.aprintf("%s.%s", unsigned, signature64), {}
}

credential_text_valid :: proc(text: string) -> bool {
	if text == "" || len(text) > 16384 {
		return false
	}

	for c in text {
		if c < 32 || c == 127 {
			return false
		}
	}

	return true
}

// Google exports two-prime RSA in an unencrypted PKCS#8 PRIVATE KEY PEM.
// Strict DER import and the native operational key self-test live in core.
// This wrapper owns PEM cleanup and Google's existing modulus-size policy.
service_key_decode :: proc(
	key: ^rsa.Private_Key,
	encoded: string,
) -> Error {
	if key == nil || len(encoded) == 0 || len(encoded) > 65536 {return {kind = .Invalid_Private_Key}}
	block, rest, pe := pem.decode(transmute([]u8)encoded)
	if pe != nil || block == nil {
		return {kind = .Invalid_Private_Key}
	}

	defer pem.block_delete(block)
	if block.label != pem.LABEL_PRIVATE_KEY ||
	   strings.trim_space(cast(string)rest) != "" {
		return {kind = .Invalid_Private_Key}
	}

	return service_key_import_checked(key, block.data[:], x509.parse_pkcs8_rsa)
}

// Deprecated: retained for existing vendored callers. New callers can use the
// core parser directly; Google's modulus-strength policy remains here.
service_rsa_decode :: proc(key: ^rsa.Private_Key, der: []u8) -> Error {
	return service_key_import_checked(key, der, x509.parse_pkcs1_rsa)
}

@(private)
service_key_import_checked :: proc(
	key: ^rsa.Private_Key,
	der: []u8,
	parse: proc(_: ^rsa.Private_Key, _: []u8) -> x509.Private_Key_Error,
) -> Error {
	if key == nil {return {kind = .Invalid_Private_Key}}
	candidate: rsa.Private_Key
	defer rsa.private_key_clear(&candidate)
	if error := parse(&candidate, der); error.kind != .None {
		return {kind = .Invalid_Private_Key}
	}
	// Preserve Google's existing 256-512-byte modulus policy independently of
	// the core importer's broader native RSA range. A rejection leaves key intact.
	key_size := rsa.private_key_size(&candidate)
	if key_size < 256 || key_size > 512 {return {kind = .Invalid_Private_Key}}
	rsa.private_key_clear(key)
	rsa.private_key_set(key, &candidate)
	return {}
}

// Scope changes require a separate/cleared client token cache. Existing Sheets
// callers keep their default; Drive providers request only their explicit scope.
credentials_set_scope :: proc(credentials: ^Credentials, scope: string) -> Error {
	if credentials == nil || credentials.allocator.procedure == nil {
		return {kind = .Invalid_Credentials}
	}
	if !credentials_scope_valid(scope) {
		return {kind = .Invalid_Credentials}
	}
	owned, allocation_error := strings.clone(scope, credentials.allocator)
	if allocation_error != nil {return {kind = .Allocation_Failed}}
	delete(credentials.scope, credentials.allocator)
	credentials.scope = owned
	return {}
}

SHEETS_READONLY_SCOPE :: "https://www.googleapis.com/auth/spreadsheets.readonly"
DRIVE_READONLY_SCOPE :: "https://www.googleapis.com/auth/drive.readonly"
DRIVE_METADATA_SCOPE :: "https://www.googleapis.com/auth/drive.metadata.readonly"

// Accept at most one known permission per service. Single-service scopes remain
// valid; write and readonly permissions for the same service cannot be combined.
// Duplicate, unknown, empty or whitespace-padded scopes are never broadened.
credentials_scope_valid :: proc(scope: string) -> bool {
	if len(scope) == 0 || len(scope) > 256 {return false}
	mask: u8
	start := 0
	for end in 0..=len(scope) {
		if end < len(scope) && scope[end] != ' ' {continue}
		token := scope[start:end]
		bit: u8
		switch token {
		case SHEETS_SCOPE: bit = 1
		case SHEETS_READONLY_SCOPE: bit = 16
		case DRIVE_SCOPE: bit = 2
		case DRIVE_READONLY_SCOPE: bit = 4
		case DRIVE_METADATA_SCOPE: bit = 8
		case: return false
		}
		if mask & bit != 0 {return false}
		mask |= bit
		start = end+1
	}
	drive, sheets := mask & 14, mask & 17
	return (drive == 0 || drive & (drive-1) == 0) &&
		(sheets == 0 || sheets & (sheets-1) == 0)
}

// Load and select permissions atomically. Both the old credential and its
// permissions survive failure; temporary secrets are erased on every path.
credentials_service_account_file_scoped :: proc(credentials: ^Credentials,
	path, scope: string,
) -> Error {
	if credentials == nil || !credentials_scope_valid(scope) {return {kind = .Invalid_Credentials}}
	next: Credentials
	defer credentials_clear(&next)
	if error := credentials_service_account_file(&next, path); error.kind != .None {return error}
	if error := credentials_set_scope(&next, scope); error.kind != .None {return error}
	credentials_clear(credentials)
	credentials^ = next
	next = {}
	return {}
}
