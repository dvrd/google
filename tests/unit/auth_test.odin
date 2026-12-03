package unit

import google "shared:google"
import "base:runtime"
import "core:bytes"
import "core:crypto"
import "core:crypto/rsa"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/pem"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
google_native_key_import_preserves_existing_key_on_bad_input_and_oom :: proc(t: ^testing.T) {
	key := new(rsa.Private_Key)
	defer free(key)
	defer rsa.private_key_clear(key)
	encoded, encode_error := pem.encode("PRIVATE KEY", #load("testdata/import_rsa_openssl_2048.der"))
	assert(encode_error == nil)
	defer delete(encoded)
	defer crypto.zero_explicit(raw_data(encoded), len(encoded))
	assert(google.service_key_decode(key, string(encoded)).kind == .None)
	before := make([]u8, size_of(rsa.Private_Key))
	defer delete(before)
	defer crypto.zero_explicit(raw_data(before), len(before))
	copy(before, (cast([^]u8)key)[:size_of(rsa.Private_Key)])
	testing.expect_value(t, google.service_key_decode(key, "bad PEM").kind, .Invalid_Private_Key)
	testing.expect(t, bytes.equal(before, (cast([^]u8)key)[:size_of(rsa.Private_Key)]))
	previous := context
	defer context = previous
	context.allocator = mem.nil_allocator()
	testing.expect_value(t, google.service_key_decode(key, string(encoded)).kind, .Invalid_Private_Key)
	assert(bytes.equal(before, (cast([^]u8)key)[:size_of(rsa.Private_Key)]))
}

@(test)
credential_file_rejects_oversized_and_malformed_input :: proc(t: ^testing.T) {
	file, open_error := os.create_temp_file("", "google-credential-fixture-*")

	if !testing.expect(t, open_error == nil) {
		return
	}

	path := strings.clone(os.name(file))
	defer delete(path)
	defer os.remove(path)
	data := make([]u8, 65537)
	defer delete(data)

	for &byte in data {
		byte = ' '
	}

	count, write_error := os.write(file, data)
	os.close(file)

	if !testing.expect(t, write_error == nil && count == len(data)) {
		return
	}

	credentials: google.Credentials
	defer google.credentials_clear(&credentials)
	error := google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Credentials, "file is rejected above 64KiB")
	testing.expect(t, os.write_entire_file(path, `{"type":"service_account"} {}`) == nil)
	error = google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Credentials, "strict JSON applies to credential files")
	testing.expect(
		t,
		os.write_entire_file(
			path,
			`{"type":"service_account","client_email":"fixture@example.test","private_key":"bad"}`,
		) ==
		nil,
	)
	error = google.credentials_service_account_file(&credentials, path)
	testing.expect(t, error.kind == .Invalid_Private_Key, "malformed PEM is rejected")
}

@(test)
service_account_rejects_foreign_token_uri_and_allows_missing_uri :: proc(t: ^testing.T) {
	encoded, pem_error := pem.encode("PRIVATE KEY", #load("testdata/import_rsa_openssl_2048.der"))
	if !testing.expect_value(t, pem_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(encoded), len(encoded))
		delete(encoded)
	}
	foreign_data, foreign_error := json.marshal(struct {
		type, client_email, private_key, token_uri: string,
	}{"service_account", "fixture@example.test", string(encoded), "https://example.invalid/token"})
	if !testing.expect_value(t, foreign_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(foreign_data), len(foreign_data))
		delete(foreign_data)
	}
	missing_uri_data, missing_uri_error := json.marshal(struct {
		type, client_email, private_key: string,
	}{"service_account", "fixture@example.test", string(encoded)})
	if !testing.expect_value(t, missing_uri_error, nil) {
		return
	}
	defer {
		crypto.zero_explicit(raw_data(missing_uri_data), len(missing_uri_data))
		delete(missing_uri_data)
	}
	file, open_error := os.create_temp_file("", "google-token-uri-fixture-*")
	if !testing.expect(t, open_error == nil) {
		return
	}
	path, path_error := strings.clone(os.name(file))
	os.close(file)
	if !testing.expect_value(t, path_error, nil) {
		return
	}
	defer delete(path)
	defer os.remove(path)
	credentials: google.Credentials
	defer google.credentials_clear(&credentials)
	if !testing.expect_value(t, os.write_entire_file(path, foreign_data), nil) {
		return
	}
	error := google.credentials_service_account_file(&credentials, path)
	testing.expect_value(t, error.kind, .Invalid_Credentials)
	if !testing.expect_value(t, os.write_entire_file(path, missing_uri_data), nil) {
		return
	}
	error = google.credentials_service_account_file(&credentials, path)
	testing.expect_value(t, error.kind, .None)
}

Scope_Fault_Allocator :: struct {
	base: mem.Allocator,
	deny: bool,
}

scope_fault_allocate :: proc(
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
	state := cast(^Scope_Fault_Allocator)data
	if state.deny && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		return nil, .Out_Of_Memory
	}
	return state.base.procedure(state.base.data, mode, size, alignment, old, old_size, location)
}

@(test)
google_least_privilege_scopes_are_exact_and_failure_preserves_owned_credentials :: proc(t: ^testing.T) {
	credentials: google.Credentials
	testing.expect_value(t, google.credentials_refresh_token(&credentials, "id", "secret", "refresh").kind, .None)
	defer google.credentials_clear(&credentials)

	for scope in ([]string {
			google.DRIVE_READONLY_SCOPE,
			google.DRIVE_METADATA_SCOPE,
			google.SHEETS_READONLY_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE,
		}) {
		testing.expect_value(t, google.credentials_set_scope(&credentials, scope).kind, .None)
		testing.expect_value(t, credentials.scope, scope)
	}

	before := credentials.scope

	for scope in ([]string {
			"",
			"unexpected-scope",
			google.SHEETS_SCOPE + " " + google.SHEETS_SCOPE,
			" " + google.SHEETS_SCOPE,
			google.DRIVE_SCOPE + " " + google.DRIVE_READONLY_SCOPE,
			google.SHEETS_SCOPE + " " + google.SHEETS_READONLY_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.SHEETS_SCOPE,
			google.SHEETS_READONLY_SCOPE + " " + google.SHEETS_READONLY_SCOPE,
		}) {
		testing.expect_value(t, google.credentials_set_scope(&credentials, scope).kind, .Invalid_Credentials)
		testing.expect_value(t, credentials.scope, before)
	}

	previous := context.allocator
	context.allocator = mem.nil_allocator()
	failure := google.credentials_set_scope(&credentials, google.DRIVE_READONLY_SCOPE)
	context.allocator = previous
	// Credentials retain their original allocator, independently of current context.
	testing.expect_value(t, failure.kind, .None)
	testing.expect_value(t, credentials.scope, google.DRIVE_READONLY_SCOPE)
	fault := Scope_Fault_Allocator {
		base = context.allocator,
	}

	context.allocator = {
		procedure = scope_fault_allocate,
		data      = &fault,
	}

	owned: google.Credentials
	create_error := google.credentials_refresh_token(&owned, "id", "secret", "refresh")
	context.allocator = previous

	if !testing.expect_value(t, create_error.kind, .None) {
		return
	}

	defer google.credentials_clear(&owned)
	fault.deny = true
	copy_error := google.credentials_set_scope(&owned, google.DRIVE_METADATA_SCOPE)
	testing.expect_value(t, copy_error.kind, .Allocation_Failed)
	testing.expect_value(t, owned.scope, "")
	testing.expect_value(t, owned.client_id, "id")
}

@(test)
google_scoped_file_load_is_atomic_and_signs_only_selected_permissions :: proc(t: ^testing.T) {
	encoded, pem_error := pem.encode("PRIVATE KEY", #load("testdata/import_rsa_openssl_2048.der"))

	if !testing.expect_value(t, pem_error, nil) {
		return
	}

	defer {
		crypto.zero_explicit(raw_data(encoded), len(encoded))
		delete(encoded)
	}

	data, json_error := json.marshal(struct {
		type, client_email, private_key: string,
	}{"service_account", "synthetic@example.test", string(encoded)})
	if !testing.expect_value(t, json_error, nil) {
		return
	}

	defer {
		crypto.zero_explicit(raw_data(data), len(data))
		delete(data)
	}

	directory, file_error := os.make_directory_temp("", "google-scoped-*", context.allocator)

	if !testing.expect_value(t, file_error, nil) {
		return
	}

	defer {
		os.remove_all(directory)
		delete(directory)
	}

	filename := fmt.aprintf("%s/credentials.json", directory)
	defer delete(filename)
	testing.expect_value(t, os.write_entire_file(filename, data), nil)
	credentials: google.Credentials
	defer google.credentials_clear(&credentials)

	for scope in ([]string {
			google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
			google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE,
		}) {
		testing.expect_value(
			t,
			google.credentials_service_account_file_scoped(&credentials, filename, scope).kind,
			.None,
		)
		// A conflicting request must preserve the exact already-selected JWT scope.
		testing.expect_value(
			t,
			google.credentials_set_scope(&credentials, google.SHEETS_SCOPE + " " + google.SHEETS_READONLY_SCOPE).kind,
			.Invalid_Credentials,
		)
		testing.expect_value(t, credentials.scope, scope)
		assertion, sign_error := google.service_assertion(&credentials, 1700000000)
		if !testing.expect_value(t, sign_error.kind, .None) {
			return
		}
		defer delete(assertion)
		parts := strings.split(assertion, ".")
		defer delete(parts)
		claims, decode_error := base64.decode(parts[1], base64.DEC_URL_TABLE, options = {.No_Padding})
		if !testing.expect_value(t, decode_error, nil) {
			return
		}
		defer delete(claims)
		value, parse_error := google.decode_json(claims)
		if !testing.expect_value(t, parse_error, .None) {
			return
		}
		defer json.destroy_value(value)
		object, object_ok := value.(json.Object)
		if !testing.expect(t, object_ok) {
			return
		}
		actual, _ := object["scope"].(json.String)
		testing.expect_value(t, string(actual), scope)
		before := credentials.client_email
		failure := google.credentials_service_account_file_scoped(
			&credentials,
			"/nonexistent/google-test-no-io",
			"invalid",
		)
		testing.expect_value(t, failure.kind, .Invalid_Credentials)
		testing.expect_value(t, credentials.client_email, before)
		testing.expect_value(t, credentials.scope, scope)
	}
}

@(test)
credentials_scope_valid_allows_one_permission_per_service :: proc(t: ^testing.T) {
	SHEETS :: google.SHEETS_SCOPE
	SHEETS_READ :: google.SHEETS_READONLY_SCOPE
	DRIVE :: google.DRIVE_SCOPE
	DRIVE_READ :: google.DRIVE_READONLY_SCOPE
	DRIVE_METADATA :: google.DRIVE_METADATA_SCOPE

	for scope in ([]string {
			SHEETS,
			SHEETS_READ,
			DRIVE,
			DRIVE_READ,
			DRIVE_METADATA,
			SHEETS + " " + DRIVE,
			DRIVE_READ + " " + SHEETS_READ,
			DRIVE_METADATA + " " + SHEETS,
		}) {
		testing.expectf(t, google.credentials_scope_valid(scope), "%q", scope)
	}
	for scope in ([]string {
			"",
			" " + SHEETS,
			SHEETS + " ",
			SHEETS + "  " + DRIVE,
			SHEETS + " " + SHEETS,
			SHEETS + " " + SHEETS_READ,
			DRIVE + " " + DRIVE_READ,
			DRIVE_READ + " " + DRIVE_METADATA,
			"https://www.googleapis.com/auth/cloud-platform",
			SHEETS + "\t" + DRIVE,
		}) {
		testing.expectf(t, !google.credentials_scope_valid(scope), "%q", scope)
	}
}

@(test)
credential_text_valid_rejects_control_characters_and_oversized_text :: proc(t: ^testing.T) {
	testing.expect(t, google.credential_text_valid("client-id.apps.googleusercontent.com"))
	testing.expect(t, google.credential_text_valid("secret with spaces and é"))
	for text in ([]string{"", "a\nb", "a\tb", "a\x00b", "a\x7fb"}) {
		testing.expectf(t, !google.credential_text_valid(text), "%q", text)
	}
	longest := make([]u8, 16384)
	defer delete(longest)
	for &c in longest {
		c = 'k'
	}
	testing.expect(t, google.credential_text_valid(string(longest)))
	too_long := make([]u8, 16385)
	defer delete(too_long)
	for &c in too_long {
		c = 'k'
	}
	testing.expect(t, !google.credential_text_valid(string(too_long)))
}
