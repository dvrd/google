# Isolated native Google qualification

This plan-first tool calls the actual Odin Google SDK through Surf. It never
creates a cloud project, service account, spreadsheet, folder, sharing permission
or scheduled job. Resource creation is a separate operator step. Offline tests
use synthetic providers; a passing build/test is not live Google qualification.

Prepare one dedicated folder named **Webtools Qualification**, containing one
dedicated spreadsheet also named **Webtools Qualification**. That spreadsheet
must have a tab named **WebtoolsQualification**. Reserve its **A1:B1** exclusively
for this test and leave both cells empty. The tool refuses other names, a missing
parent relationship, a missing tab, foreign cell contents or a mismatched range.
Use a dedicated service-account key shared only with these scratch resources.
Never select an application spreadsheet or a folder containing business data.

Create a private0600 manifest outside Git with exactly these fields:

```json
{
  "schema": 1,
  "credential_file": "/absolute/private/google-service-account.json",
  "spreadsheet_id": "REPLACE_WITH_SCRATCH_SPREADSHEET_ID",
  "drive_folder_id": "REPLACE_WITH_SCRATCH_FOLDER_ID",
  "allow_write": false
}
```

Replace the IDs; placeholder IDs are rejected. Credential contents are never
embedded in this manifest. The credential file must be an owned0600 regular file;
the state directory is owned0700 with0600 records. Use one state/manifest owner
for this resource pair; do not run cloned manifests from multiple hosts.

From the parent shared directory, build with its matching compiler/Core:

```sh
../odin build google/tests/live_qualification \
  -collection:shared="$PWD" -thread-count:1 -vet -warnings-as-errors \
  -out:/tmp/google-live-qualification
python3 google/tests/live_qualification/run.py plan \
  --scope "$PRIVATE_SCOPE" --binary /tmp/google-live-qualification \
  --state-dir "$PRIVATE_STATE"
```

Planning validates scope and pins the binary/scope SHA256 and a new run ID. It
does not read credential contents, launch the probe or contact Google. State is
never silently replaced. The native probe independently checks the scope hash
before loading a key. Review this concrete plan before running:

```sh
python3 google/tests/live_qualification/run.py run \
  --scope "$PRIVATE_SCOPE" --state-dir "$PRIVATE_STATE" --live
```

Default read-only qualification requests exactly Sheets readonly plus Drive
metadata readonly. Google permits
[Sheets value GETs](https://developers.google.com/workspace/sheets/api/reference/rest/v4/spreadsheets.values/get)
with `spreadsheets.readonly`, and
[Drive metadata GETs](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/get)
with `drive.metadata.readonly`. This avoids the additional Drive content-download
access of `drive.readonly` documented in the
[Drive scope reference](https://developers.google.com/workspace/drive/api/guides/api-specific-auth).
Sheets scopes still cover accessible spreadsheet files, rather than a single
range; the probe's existing resource and route guards remain necessary.
It verifies folder/spreadsheet identity and parentage, the reserved tab/range,
token-cache reuse and controlled local cache expiry against real OAuth. It
shortens only the cached expiry metadata to real UTC +61 seconds, verifies a cache
hit, waits two seconds within the existing process deadline, samples real
UTC again, and verifies exactly one refresh at the SDK's 60-second safety margin
followed by cache reuse and a read-only GET. It never clears the cache, advances
JWT timestamps, changes the OS clock, weakens credentials or logs a bearer.
This exercises the expiry branch with a real provider; it does not wait for the
provider token's natural approximately one-hour lifetime or claim credential
rotation, throttling or all API coverage. Offline tests inject a clock/wait and
exercise the same branch without sleeping.

Set `allow_write=true` **before planning** to test a mutation. That selects Sheets
write plus Drive metadata readonly permissions. The only write target is the
fixed two-cell range. The first cell contains the persisted32-hex run ID; the
second contains the fixed `odin-google-qualification` marker. No application
data is generated. The tool persists write intent before one POST, reads the
result back, then persists cleanup intent before clearing just its matching
pair. Foreign data is never cleared. No Drive files or public permissions are
created. No credentials, resource IDs, cell contents, request bodies or provider
bodies are written to output; receipts contain hashes, phases and typed results.

An interrupted/ambiguous mutation leaves its durable intent and stops. Repeating
`run` cannot resend. After operator review, use an explicit read-only reconciliation:

```sh
python3 google/tests/live_qualification/run.py reconcile \
  --scope "$PRIVATE_SCOPE" --state-dir "$PRIVATE_STATE" --live
```

Matching cells establish owned observed state, not recipient delivery or absence
of all external effects. An absent pair after ambiguous write remains unknown;
the tool does not infer that the write never happened. A reconciled `WRITTEN`
pair can be cleared explicitly with the `cleanup` command using the same flags.
Ambiguous cleanup remains pending until a subsequent read observes empty cells.
Unknown/foreign results never mint a new run ID, overwrite state or retry POST.

An acknowledged POST remains `Response_Received` even if its later verification
GET was not sent or failed. Failed readback reports `cells=Unverified`, never
empty/owned success. Receipts retain separate `write_result` and `cleanup_result`
records so a later cleanup diagnostic cannot erase prior mutation evidence.

`receipt.json` distinguishes `READ_ONLY_QUALIFIED`, `COMPLETE`, and unresolved
intent. Only the first two have `qualified=true`, for their explicitly selected
scope. The whole native action sequence is bounded to180 seconds; each child to
90 seconds/24 HTTP calls, each request to10 seconds and128KiB response, stdout
to8KiB. Stderr is discarded. TLS trust is native; HTTP, redirects and HTTP3 are
disabled. This is a finite manual qualification, not a background service.

Before credentials/networking, the probe loads an explicit native system
`Root_Pool`. Its lifetime covers the entire Google client and all HTTP/TLS calls;
client cleanup precedes pool destruction. Missing/failed trust loading stops
with `Trust_Root_Error`, a bounded `trust_kind`, and `Not_Sent`. Verification is
never bypassed, no private CA override is accepted, and no fallback to nil roots
or an insecure transport is attempted.

Offline verification, with no credentials or provider calls:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover \
  -s google/tests/live_qualification -p 'test_*.py' -v
../odin test google/tests/live_qualification -collection:shared="$PWD" \
  -thread-count:1 -vet -warnings-as-errors -sanitize:address \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -out:/tmp/google-live-qualification-tests
```

The native fake executes real SDK token/Drive/Sheets functions through an injected
provider. Tests cover identity refusals, cache/refresh, exact owned write/readback,
cleanup, unknown-write no replay, and URL/budget guards. Runner tests cover durable
intent-before-call, plan-only behavior, binding/singleton/permissions, explicit
reconciliation, process output limits and redaction. Real provider403/429,
pagination, long-lived expiry and key rotation need separate scoped live evidence;
existing SDK offline tests retain their more detailed fake-provider coverage.

The offline qualification fault matrix injects API401,403,429 and503 through the
SDK executor boundary. It checks one OAuth exchange/one failing metadata read,
no hidden request replay or mutation,401 token-cache invalidation, typed status
retention and redacted receipts. Runner controls keep failed read/write intents
bound to the original run ID and require explicit reconciliation/review. These
are deterministic failure controls, not actual provider throttling, natural
credential expiry or restricted-role evidence. Deliberate request floods and
project quota changes are outside this test; prior live denial/cache-expiry and
storage-quota receipts must retain their separate, narrower descriptions.
