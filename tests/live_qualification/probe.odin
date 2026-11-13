package main

import google "shared:google"
import http "shared:http"
import surf "shared:surf"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"

Probe_Context :: struct {
 scope: Scope,
 action: Action,
 deadline: time.Tick,
 requests, token_exchanges: int,
 execute: google.HTTP_Execute,
 data: rawptr,
}

request_allowed :: proc(peer: ^Probe_Context, request: http.Request) -> bool {
 if len(request.url) > 16384 {return false}
 if request.url == google.TOKEN_URL {return request.method == .POST}
 sheet := fmt.aprintf("%s%s", google.SHEETS_URL, peer.scope.spreadsheet_id)
 defer delete(sheet)
 if strings.has_prefix(request.url, sheet) {
  suffix := request.url[len(sheet):]
  if request.method == .GET &&
     (strings.has_prefix(suffix, "?") || strings.has_prefix(suffix, "/values/")) {return true}
  if request.method == .POST && (peer.action == .Write || peer.action == .Cleanup) {
   return suffix == "/values:batchUpdate"
  }
 }
 if request.method != .GET {return false}
 for id in ([2]string{peer.scope.spreadsheet_id, peer.scope.drive_folder_id}) {
  prefix := fmt.aprintf("%s/%s?", google.DRIVE_FILES_URL, id)
  valid := strings.has_prefix(request.url, prefix)
  delete(prefix)
  if valid {return true}
 }
 return false
}

guarded_execute :: proc(request: http.Request, config: surf.Config,
 allocator: mem.Allocator) -> (surf.Response, surf.HTTP_Error) {
 peer := cast(^Probe_Context)context.user_ptr
 if peer == nil || peer.requests >= 24 || !request_allowed(peer, request) {
  return {}, {kind = .Invalid_Config, write_effect = .Not_Sent}
 }
 remaining := time.tick_diff(time.tick_now(), peer.deadline)
 if remaining <= 0 {return {}, {kind = .IO_Failed,
  transport = {kind = .Timeout}, write_effect = .Not_Sent}}
 bounded := config
 bounded.timeout = min(10*time.Second, remaining)
 bounded.setup_timeout = min(5*time.Second, remaining)
 bounded.max_redirects = 0
 bounded.allow_http = false
 bounded.http3 = false
 bounded.max_body_size = 128 << 10
 peer.requests += 1
 if request.url == google.TOKEN_URL {peer.token_exchanges += 1}
 if peer.execute != nil {return peer.execute(request, bounded, allocator)}
 return surf.execute(request, bounded, allocator)
}

resource_file :: proc(client: ^google.Client, id, mime, parent: string,
 now: i64) -> Result {
 document, error := google.drive_file_get(client, id, now)
 if error.kind != .None {return result_provider(error)}
 defer google.document_destroy(&document)
 object, valid := document.value.(json.Object)
 actual_id, id_ok := object["id"].(json.String)
 name, name_ok := object["name"].(json.String)
 actual_mime, mime_ok := object["mimeType"].(json.String)
 trashed, trash_ok := object["trashed"].(json.Boolean)
 if !valid || !id_ok || actual_id != id || !name_ok || name != QUALIFICATION_NAME ||
    !mime_ok || actual_mime != mime || !trash_ok || trashed {
  return {reason = .Resource_Mismatch}
 }
 if parent != "" {
  parents, parents_ok := object["parents"].(json.Array)
  if !parents_ok || len(parents) != 1 {return {reason = .Resource_Mismatch}}
  text, parent_ok := parents[0].(json.String)
  if !parent_ok || text != parent {return {reason = .Resource_Mismatch}}
 }
 return {ok = true}
}

resource_check :: proc(client: ^google.Client, scope: Scope, now: i64) -> Result {
 folder := resource_file(client, scope.drive_folder_id, google.DRIVE_FOLDER_MIME, "", now)
 if !folder.ok {return folder}
 file := resource_file(client, scope.spreadsheet_id,
  "application/vnd.google-apps.spreadsheet", scope.drive_folder_id, now)
 if !file.ok {return file}
 document, error := google.sheets_metadata(client, scope.spreadsheet_id, now)
 if error.kind != .None {return result_provider(error)}
 defer google.document_destroy(&document)
 object, valid := document.value.(json.Object)
 id, id_ok := object["spreadsheetId"].(json.String)
 sheets, sheets_ok := object["sheets"].(json.Array)
 if !valid || !id_ok || id != scope.spreadsheet_id || !sheets_ok || len(sheets) > 100 {
  return {reason = .Resource_Mismatch}
 }
 found := false
 for sheet in sheets {
  item, item_ok := sheet.(json.Object)
  properties, props_ok := item["properties"].(json.Object)
  title, title_ok := properties["title"].(json.String)
  if item_ok && props_ok && title_ok && title == QUALIFICATION_TAB {found = true}
 }
 return {ok = found, reason = .None if found else .Resource_Mismatch}
}

cells_read :: proc(client: ^google.Client, scope: Scope, run_id: string,
 now: i64) -> Result {
 values, error := google.sheets_values_get(client, scope.spreadsheet_id,
  QUALIFICATION_RANGE, now, .Unformatted)
 if error.kind != .None {return result_provider(error)}
 defer google.values_destroy(&values)
 if values.range != QUALIFICATION_RANGE && values.range != "'WebtoolsQualification'!A1:B1" {
  return {reason = .Response_Mismatch}
 }
 if len(values.rows) == 0 {return {ok = true, cells = .Empty}}
 if len(values.rows) != 1 {return {reason = .Foreign_Cell, cells = .Foreign}}
 row, row_ok := values.rows[0].(json.Array)
 if !row_ok || len(row) > 2 {return {reason = .Foreign_Cell, cells = .Foreign}}
 if len(row) == 0 {return {ok = true, cells = .Empty}}
 first, first_ok := row[0].(json.String)
 second: string
 second_ok: bool
 if len(row) == 2 {second, second_ok = row[1].(json.String)}
 if first_ok && first == "" && (len(row) == 1 || second_ok && second == "") {
  return {ok = true, cells = .Empty}
 }
 if first_ok && first == run_id && second_ok && second == QUALIFICATION_VALUE {
  return {ok = true, cells = .Owned}
 }
 return {reason = .Foreign_Cell, cells = .Foreign}
}

cells_write :: proc(client: ^google.Client, scope: Scope, run_id: string,
 action: Action, now: i64) -> Result {
 if !scope.allow_write {return {reason = .Write_Disabled}}
 before := cells_read(client, scope, run_id, now)
 if !before.ok {return before}
 if action == .Write && before.cells == .Owned {return before}
 if action == .Cleanup && before.cells == .Empty {return before}
 row := [2]google.Cell{run_id, QUALIFICATION_VALUE}
 expected := Cells.Owned
 if action == .Cleanup {row = {"", ""}; expected = .Empty}
 updates := [1]google.Value_Update{{range = QUALIFICATION_RANGE, values = [][]google.Cell{row[:]}}}
 written, error := google.sheets_values_write(client, scope.spreadsheet_id, updates[:], now, .Raw)
 if error.kind != .None {return result_provider(error)}
 if written.updated_cells != 2 {return {reason = .Response_Mismatch,
  write_effect = .Response_Received}}
 after := cells_read(client, scope, run_id, now)
 // This POST already received its successful provider response. A later GET
 // failure describes readback only and cannot turn that mutation into Not_Sent.
 after.write_effect = .Response_Received
 if !after.ok {return after}
 if after.cells != expected {return {reason = .Response_Mismatch,
  write_effect = .Response_Received}}
 return after
}

probe :: proc(client: ^google.Client, scope: Scope, action: Action,
 run_id: string, now: i64) -> Result {
 if !run_id_valid(run_id) {return {reason = .Invalid_Arguments}}
 checked := resource_check(client, scope, now)
 if !checked.ok {return checked}
 if action == .Read {
  first, first_error := google.access_token(client, now)
  if first_error.kind != .None {return result_provider(first_error)}
  second, second_error := google.access_token(client, now)
  if second_error.kind != .None {return result_provider(second_error)}
  if first == "" || first != second {return {reason = .Response_Mismatch}}
  google.client_token_clear(client)
  _, refresh_error := google.access_token(client, now)
  if refresh_error.kind != .None {return result_provider(refresh_error)}
 }
 if action == .Read || action == .Reconcile {return cells_read(client, scope, run_id, now)}
 return cells_write(client, scope, run_id, action, now)
}
