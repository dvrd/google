package main

import google "shared:google"
import surf "shared:surf"
import "core:crypto/sha2"
import tls "core:crypto/tls"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

QUALIFICATION_NAME :: "Webtools Qualification"
QUALIFICATION_TAB :: "WebtoolsQualification"
QUALIFICATION_RANGE :: "WebtoolsQualification!A1:B1"
QUALIFICATION_VALUE :: "odin-google-qualification"

Scope :: struct {
	credential_file, spreadsheet_id, drive_folder_id: string,
	allow_write:                                      bool,
}
Action :: enum {
	Read,
	Write,
	Reconcile,
	Cleanup,
}
Reason :: enum {
	None,
	Invalid_Arguments,
	Invalid_Scope,
	Credential_Error,
	Request_Limit,
	Provider_Error,
	Resource_Mismatch,
	Foreign_Cell,
	Write_Disabled,
	Response_Mismatch,
	Trust_Root_Error,
}
// A zero result must never imply that an unread range was empty.
Cells :: enum {
	Unverified,
	Empty,
	Owned,
	Foreign,
}
Result :: struct {
	schema:                    int,
	ok:                        bool,
	reason:                    Reason,
	provider_kind:             google.Error_Kind,
	trust_kind:                tls.Root_Error_Kind,
	provider_status:           int,
	write_effect:              surf.HTTP_Write_Effect,
	cells:                     Cells,
	requests, token_exchanges: int,
}

run_id_valid :: proc(value: string) -> bool {
	if len(value) != 32 {
		return false
	}

	for c in value {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}

	return true
}

scope_decode :: proc(data: []u8) -> (Scope, json.Value, bool) {
	depth := 0
	quoted, escaped := false, false

	for c in data {
		if quoted {
			if escaped {
				escaped = false
				continue
			}

			if c == '\\' {
				escaped = true
				continue
			}

			if c == '"' {
				quoted = false
			}

			continue
		}

		if c == '"' {
			quoted = true
			continue
		}

		if c == '[' {
			return {}, {}, false
		}

		if c == '{' {
			depth += 1

			if depth > 1 {
				return {}, {}, false
			}
		}

		if c == '}' {
			depth -= 1
		}
	}

	value, error := google.decode_json(data)

	if error != .None {
		return {}, {}, false
	}

	object, object_ok := value.(json.Object)
	success := false

	defer if !success {
		json.destroy_value(value)
	}

	if !object_ok || len(object) != 5 {
		return {}, {}, false
	}

	schema, schema_ok := object["schema"].(json.Integer)
	credential, credential_ok := object["credential_file"].(json.String)
	spreadsheet, spreadsheet_ok := object["spreadsheet_id"].(json.String)
	folder, folder_ok := object["drive_folder_id"].(json.String)
	allow_write, write_ok := object["allow_write"].(json.Boolean)
	if !schema_ok ||
	   schema != 1 ||
	   !credential_ok ||
	   !spreadsheet_ok ||
	   !folder_ok ||
	   !write_ok ||
	   !os.is_absolute_path(credential) ||
	   len(credential) > 4096 ||
	   strings.contains_rune(credential, 0) ||
	   !google.spreadsheet_id_valid(spreadsheet) ||
	   !google.spreadsheet_id_valid(folder) ||
	   spreadsheet == folder {
		return {}, {}, false
	}

	success = true

	return {credential, spreadsheet, folder, allow_write}, value, true
}

result_provider :: proc(error: google.Error) -> Result {
	return {
		schema = 1,
		reason = .Provider_Error,
		provider_kind = error.kind,
		provider_status = error.status,
		write_effect = error.http.write_effect,
	}
}

probe_http_config :: proc(roots: ^tls.Root_Pool) -> surf.Config {
	config := surf.Config {
		timeout       = 10 * time.Second,
		setup_timeout = 5 * time.Second,
		max_body_size = 128 << 10,
	}

	if roots != nil && roots.count > 0 && roots.count <= len(roots.roots) {
		config.tls.root_cas = roots.roots[:roots.count]
	}

	return config
}

probe_trust_error :: proc(error: tls.Root_Error_Kind) -> Result {
	return {schema = 1, reason = .Trust_Root_Error, trust_kind = error, write_effect = .Not_Sent}
}

probe_permissions :: proc(allow_write: bool) -> string {
	if allow_write {
		return google.SHEETS_SCOPE + " " + google.DRIVE_METADATA_SCOPE
	}

	return google.SHEETS_READONLY_SCOPE + " " + google.DRIVE_METADATA_SCOPE
}

probe_live :: proc(scope: Scope, action: Action, run_id: string) -> Result {
	deadline := time.tick_add(time.tick_now(), 90 * time.Second)
	roots: tls.Root_Pool
	// Client/TLS configurations borrow this stable pool. Register its destruction
	// before Client so the later Client cleanup runs first on every return path.
	defer tls.root_pool_destroy(&roots)
	loaded := tls.root_pool_load_system(&roots)

	if loaded.kind != .None {
		return probe_trust_error(loaded.kind)
	}

	if roots.count == 0 {
		return probe_trust_error(.No_Certificates)
	}

	credentials: google.Credentials
	permissions := probe_permissions(scope.allow_write)
	error := google.credentials_service_account_file_scoped(&credentials, scope.credential_file, permissions)

	if error.kind != .None {
		return {schema = 1, reason = .Credential_Error}
	}

	defer google.credentials_clear(&credentials)
	peer := Probe_Context {
		scope    = scope,
		action   = action,
		deadline = deadline,
	}

	previous := context.user_ptr
	context.user_ptr = &peer
	defer context.user_ptr = previous
	client := google.Client {
		credentials     = &credentials,
		execute         = guarded_execute,
		cache_allocator = context.allocator,
		http_config     = probe_http_config(&roots),
	}

	defer google.client_clear(&client)
	result := probe(&client, scope, action, run_id, time.now()._nsec / 1_000_000_000)
	result.schema = 1
	result.requests = peer.requests
	result.token_exchanges = peer.token_exchanges

	return result
}

main_run :: proc() -> Result {
	if len(os.args) != 9 ||
	   os.args[1] != "--scope" ||
	   os.args[3] != "--run-id" ||
	   os.args[5] != "--action" ||
	   os.args[7] != "--scope-sha256" ||
	   !run_id_valid(os.args[4]) {
		return {schema = 1, reason = .Invalid_Arguments}
	}

	action: Action

	switch os.args[6] {
	case "read":
		action = .Read
	case "write":
		action = .Write
	case "reconcile":
		action = .Reconcile
	case "cleanup":
		action = .Cleanup
	case:
		return {schema = 1, reason = .Invalid_Arguments}
	}

	bytes, read_error := google.read_limited(os.args[2], 16384)

	if read_error.kind != .None {
		return {schema = 1, reason = .Invalid_Scope}
	}

	defer delete(bytes)
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	digest: [32]u8
	sha2.final(&hash, digest[:])
	encoded, encode_error := hex.encode(digest[:])

	if encode_error != nil {
		return {schema = 1, reason = .Invalid_Scope}
	}

	defer delete(encoded)

	if string(encoded) != os.args[8] {
		return {schema = 1, reason = .Invalid_Scope}
	}

	scope, document, valid := scope_decode(bytes)

	if !valid {
		return {schema = 1, reason = .Invalid_Scope}
	}

	defer json.destroy_value(document)

	return probe_live(scope, action, os.args[4])
}

main :: proc() {
	result := main_run()
	data, error := json.marshal(result, {use_enum_names = true})

	if error != nil {
		fmt.println(`{"schema":1,"ok":false,"reason":"Encoding"}`); os.exit(2)
	}

	fmt.println(string(data))
	delete(data)

	if !result.ok {
		os.exit(2)
	}
}
