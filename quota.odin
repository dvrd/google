package google

import "core:sync"
import "core:time"
import "core:strings"

Quota_Target :: enum {Sheets, All}

// The caller owns this stable cell and chooses the cooldown policy. A gate does
// not serialize Client's token cache, schedule retries, or retain request data.
Quota_Gate :: struct {
	mutex: sync.Mutex,
	until_s: i64,
	cooldown_s: i64,
}

quota_gate_init :: proc(gate: ^Quota_Gate, cooldown_s: i64) -> Error {
	if gate == nil || cooldown_s < 1 || cooldown_s > 86400 {return {kind = .Invalid_Config}}
	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)
	if gate.cooldown_s != 0 {return {kind = .Invalid_Config}}
	gate.cooldown_s = cooldown_s
	return {}
}

quota_gate_blocked :: proc(gate: ^Quota_Gate, now_s: i64) -> bool {
	if gate == nil || now_s < 0 {return false}
	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)
	return now_s < gate.until_s
}

quota_gate_mark :: proc(gate: ^Quota_Gate, now_s: i64) -> Error {
	if gate == nil {return {kind = .Invalid_Config}}
	if now_s < 0 {return {kind = .Invalid_Time}}
	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)
	if gate.cooldown_s < 1 || gate.cooldown_s > 86400 {return {kind = .Invalid_Config}}
	until := max(i64)
	if now_s <= max(i64)-gate.cooldown_s {until = now_s+gate.cooldown_s}
	gate.until_s = max(gate.until_s, until)
	return {}
}

quota_client_gate :: proc(client: ^Client) -> ^Quota_Gate {
	if client == nil {return nil}
	return client.quota_gate
}

quota_request_check :: proc(client: ^Client, url: string, now: i64) -> Error {
	if now < 0 || now > max(i64)-86400 {return {kind = .Invalid_Time}}
	if client == nil {return {kind = .Invalid_Config}}
	if client.quota_target != .Sheets && client.quota_target != .All {
		return {kind = .Invalid_Config}
	}
	gate := client.quota_gate
	if gate == nil {return {}}
	sync.mutex_lock(&gate.mutex)
	defer sync.mutex_unlock(&gate.mutex)
	if gate.cooldown_s < 1 || gate.cooldown_s > 86400 {return {kind = .Invalid_Config}}
	applies := client.quota_target == .All || strings.has_prefix(url, SHEETS_URL)
	if applies && now < gate.until_s {return {kind = .Rate_Limited, status = 429}}
	return {}
}

quota_response_error :: proc(client: ^Client, status: int, body: []u8,
	now: i64, started: time.Tick,
) -> Error {
	error := status_error(status)
	error.retry_hint = retry_response_hint(body)
	gate := quota_client_gate(client)
	// Provider observations share the gate; target selects admissions, not evidence.
	if gate != nil && error.retry_hint == .Quota &&
	   now >= 0 && now <= max(i64)-86400 {
		elapsed := clamp(i64(time.tick_since(started)/time.Second), 0, 86400)
		mark_error := quota_gate_mark(gate, now+elapsed)
		if mark_error.kind == .None {error.kind = .Rate_Limited}
	}
	return error
}
