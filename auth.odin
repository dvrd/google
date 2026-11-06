package google

import files "../files"

import "core:bytes"
import "core:crypto"
import "core:crypto/rsa"
import "core:encoding/asn1"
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
	scope:string,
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
// ASN.1 and the RSA implementation validate the structure and CRT key before
// signing. No new RSA arithmetic is implemented here.
service_key_decode :: proc(
	key: ^rsa.Private_Key,
	encoded: string,
) -> Error {
	block, rest, pe := pem.decode(transmute([]u8)encoded)
	if pe != nil || block == nil {
		return {kind = .Invalid_Private_Key}
	}

	defer pem.block_delete(block)
	if block.label != pem.LABEL_PRIVATE_KEY ||
	   strings.trim_space(cast(string)rest) != "" {
		return {kind = .Invalid_Private_Key}
	}

	outer := asn1.Cursor {
		data = block.data[:],
	}
	info, ie := asn1.read_sequence(&outer)
	if ie != .None || asn1.done(&outer) != .None {
		return {kind = .Invalid_Private_Key}
	}

	version, ve := asn1.read_i64(&info)
	if ve != .None || version != 0 {
		return {kind = .Invalid_Private_Key}
	}

	algorithm, ae := asn1.read_sequence(&info)
	if ae != .None {
		return {kind = .Invalid_Private_Key}
	}

	oid, oerr := asn1.read_oid(&algorithm)
	rsa_oid := []u8{0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 1}
	if oerr != .None || !bytes.equal(oid, rsa_oid) {
		return {kind = .Invalid_Private_Key}
	}

	if !asn1.is_empty(&algorithm) &&
	   asn1.read_null(&algorithm) != .None {
		return {kind = .Invalid_Private_Key}
	}

	if asn1.done(&algorithm) != .None {
		return {kind = .Invalid_Private_Key}
	}

	der, de := asn1.read_octet_string(&info)
	if de != .None || asn1.done(&info) != .None {
		return {kind = .Invalid_Private_Key}
	}

	return service_rsa_decode(key, der)
}

service_rsa_decode :: proc(key: ^rsa.Private_Key, der: []u8) -> Error {
	inner := asn1.Cursor {
		data = der,
	}
	sequence, seqerr := asn1.read_sequence(&inner)
	if seqerr != .None || asn1.done(&inner) != .None {
		return {kind = .Invalid_Private_Key}
	}

	version, ve := asn1.read_i64(&sequence)
	if ve != .None || version != 0 {
		return {kind = .Invalid_Private_Key}
	}

	parts: [8][]u8
	for &part in parts {
		p, e := asn1.read_unsigned_integer_bytes(&sequence)
		if e != .None || len(p) == 0 {
			return {kind = .Invalid_Private_Key}
		}

		part = p
	}
	if asn1.done(&sequence) != .None ||
	   len(parts[0]) < 256 ||
	   len(parts[0]) > 512 {
		return {kind = .Invalid_Private_Key}
	}

	if !rsa.private_key_set_bytes(
		key,
		parts[0],
		parts[1],
		parts[2],
		parts[3],
		parts[4],
		parts[5],
		parts[6],
		parts[7],
	) {
		return {kind = .Invalid_Private_Key}
	}

	return {}
}
// Scope changes require a separate/cleared client token cache. Existing Sheets
// callers keep their default; Drive providers request only their explicit scope.
credentials_set_scope :: proc(credentials: ^Credentials, scope: string) -> Error {
	if credentials == nil || credentials.allocator.procedure == nil {
		return {kind = .Invalid_Credentials}
	}
	if scope != SHEETS_SCOPE && scope != DRIVE_SCOPE && scope != SHEETS_SCOPE + " " + DRIVE_SCOPE {
		return {kind = .Invalid_Credentials}
	}
	owned, allocation_error := strings.clone(scope, credentials.allocator)
	if allocation_error != nil {return {kind = .Allocation_Failed}}
	delete(credentials.scope, credentials.allocator)
	credentials.scope = owned
	return {}
}
