package google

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
