package tests

import google ".."
import "core:crypto"
import "core:crypto/rsa"
import "core:encoding/pem"
import "core:encoding/asn1"
import "core:bytes"
import "core:mem"
import "core:testing"

@(test)
google_native_key_import_preserves_existing_key_on_bad_input_and_oom :: proc(t: ^testing.T) {
	key := new(rsa.Private_Key)
	defer free(key)
	defer rsa.private_key_clear(key)
	encoded, encode_error := pem.encode("PRIVATE KEY", #load("testdata/import_rsa_openssl_2048.der"))
	assert(encode_error == .None)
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
google_raw_rsa_decode_retains_legacy_callable_signature :: proc(t: ^testing.T) {
	legacy: proc(_: ^rsa.Private_Key, _: []u8) -> google.Error = google.service_rsa_decode
	outer := asn1.Cursor {
		data = #load("testdata/import_rsa_openssl_2048.der"),
	}

	info, error := asn1.read_sequence(&outer)
	assert(error == .None)
	_, error = asn1.read_i64(&info)
	assert(error == .None)
	_, error = asn1.read_sequence(&info)
	assert(error == .None)
	raw, octet_error := asn1.read_octet_string(&info)
	assert(octet_error == .None)
	key := new(rsa.Private_Key)
	defer free(key)
	defer rsa.private_key_clear(key)
	testing.expect_value(t, legacy(key, raw).kind, .None)
	testing.expect_value(t, rsa.private_key_size(key), 256)
}
