package tests

import google "shared:google"
import "core:crypto"
import "core:crypto/rsa"
import "core:encoding/pem"
import "core:bytes"
import "core:mem"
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
