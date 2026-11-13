# Google APIs

Native OAuth token exchange, Sheets and Drive clients implemented in Odin. Google service logic depends on the reusable `shared/surf` client; it does not depend on Saba or an application checkout.

## Vendoring

Place these sibling packages in a shared collection:

- `google`
- `files` (bounded configuration-file reads)
- `surf` (native HTTP/TLS execution and owned responses)
- `http`, including `http/v1`
- `ascii`
- `websocket` (currently part of Surf's dependency closure)
- `async` (currently required by Surf and the native QUIC transport)

Use a matching Odin compiler and standard library containing native `core:crypto/tls`, `core:crypto/rsa` and `core:encoding/asn1`. Google calls Surf's native `execute` path and does not link libcurl. Redirects stay off, responses stay owned by Surf until Google destroys them, and an unknown write is never replayed. Async client integration is separate.

```odin
import google "shared:google"
```

`Client.execute` accepts a Surf-compatible callback for offline fixtures or host integration. The callback returns an owned Surf response; Google destroys it after decoding. Returned `Document`, `Values`, and download responses have explicit destroy operations. Serialize use of a client and clear its token cache before changing credentials. See Token concurrency. This package does not add concurrent cache access.

Credential JSON files are limited to 64 KiB before allocation by `files.read_limited`. Failed temporary credential buffers are erased. The JSON decoder uses `core:encoding/json` with single-document, duplicate-key, numeric-range, finite-float and trailing-comma checks. It intentionally does not fall back to permissive JSON5 parsing or application-private helper packages.

## Offline checks

From this package directory, using the supported compiler for your checkout:

```sh
odin check . -no-entry-point -thread-count:1 -warnings-as-errors
odin test tests -thread-count:1 -warnings-as-errors -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 tests/standalone.py --odin /path/to/odin
```

The standalone check copies only the documented package closure into a fresh temporary project, compiles and runs a consumer, then runs the fake-provider regression suite from that copy. It requires no Mesa source, credentials, network calls, or live Google project. The tests cover strict credential/token JSON, file limits, malformed keys, token response ownership, the serialized token contract, and Sheets/Drive fixtures. Use address-sanitized runs where supported; a successful semantic check alone is not runtime certification.

## Token concurrency

Keep serialized ownership of one `Client`. Owned token snapshots and bounded refresh single-flight are deferred.

The caller serializes every operation on that client and passes non-decreasing Unix seconds. `access_token` borrows the cache until the next successful refresh, `client_token_clear`, or an API 401. Do not retain the borrow. A hit returns that same borrow. The freshness limit is `expires_at - 60`: the first call at the limit refreshes once, and a later call at that same time reuses the stored token. A second client has its own cache and refreshes on its own.

The waiter bound is zero. Nothing queues on an in-flight refresh. Cancellation or a failed token response returns an empty string, publishes no bearer, and does not satisfy a later call. The previous cache stays allocated, but it is not borrowed again while `now` remains outside the freshness window. The next serialized call exchanges again. A token-endpoint failure, including 401, does not drop the cache; an API 401 does. Clear the cache before changing credentials. Locking a quota gate does not lock this cache.

A refresh is not attached to a write. The library never replays a write: not on 401, cancellation, transport failure, an unknown write effect, or a transient hint. Reconcile an ambiguous mutation before any caller-chosen retry.

Snapshots would allocate on every call to end a lifetime that already ends at the next invalidating operation. `authenticated_request` copies the bearer before the exchange. Single-flight would add waiter capacity, cancellation, and error fan-out for overlap this contract excludes. A failed exchange is not remembered for the next caller.

## Explicit quota and permission policy

`Client.quota_gate` optionally borrows a caller-owned, stable `Quota_Gate`.
Initialize it with `quota_gate_init(&gate, cooldown_s)` before sharing it; choose
1..86400 seconds. There is no process-global default or automatic retry. The
application owns gate lifetime and chooses its clients. Default `quota_target`
blocks Sheets admissions during the cooldown; `.All` blocks all Google API
admissions. The target selects admissions only: quota evidence from any Google operation
on an opted-in client advances its shared gate. A Drive quota error therefore
blocks Sheets admissions while further Drive admissions remain allowed with
the default target; `.All` blocks both. Gate locking does not make the token cache concurrent-safe.

`Error.retry_hint` classifies bounded provider error messages as `.Quota`,
`.Transient` or `.None`. Malformed, oversized, deeply nested or unallocatable
error JSON leaves the primary HTTP status/error intact. Transport failures keep
Surf's exact typed cause and never trigger an internal replay. Applications must
reconcile an ambiguous mutation before choosing any retry.

`SHEETS_READONLY_SCOPE`, `DRIVE_READONLY_SCOPE` and `DRIVE_METADATA_SCOPE` support
least-privilege credentials. `credentials_set_scope` accepts at most one known
Drive permission and one Sheets permission (write or readonly), rejecting unknown,
duplicate or conflicting entries. Single-service scopes remain supported.
The caller chooses policy; permissions are never broadened automatically.
`credentials_service_account_file_scoped` loads and selects a scope atomically,
preserving the old credential on any failure and erasing temporary secrets.
Time arguments remain Unix seconds; any domain-specific millisecond conversion
belongs at the application boundary.

## Drive listing and permission evidence

`drive_files_list` rejects incomplete searches, pages above1000 files,
continuation tokens above4096 bytes and a repeated current token. Query text is
bounded to64KiB before encoding; callers retain the responsibility to follow
successful continuation tokens and validate the file fields their policy needs.

`drive_public_reader_present` performs at most16 permission GETs, checking up to
100 permissions per page and rejecting malformed/deleted/type/role evidence.
Permission replies are bounded to64KiB and16 JSON nesting levels before parsing.
`drive_public_reader_create` performs exactly one JSON POST. A failed or
ambiguous write is never retried inside the library; workflows persist their own
intent and reconcile with permission GETs before any later mutation.

New request URL/header allocation failures are typed `.Allocation_Failed` with
`.Not_Sent`; provider JSON allocation failures clean partial ownership and retain
`.Response_Received` plus HTTP status. A later pagination request can fail before
being sent even though preceding GET pages succeeded.
