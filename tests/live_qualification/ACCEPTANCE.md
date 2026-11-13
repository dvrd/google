# Google415 criterion and evidence mapping

The selected native OAuth/Sheets/Drive scratch-resource scope meets the issue's
requirements with actual provider success/denial/controlled-expiry evidence and
separate deterministic quota, serialization and uncertain-write controls. This
mapping is prepared for root review; it does not change Linear or publish code.
No SDK, probe or test logic changes are needed for these criteria.

The reviewed source is `bb24732ac5cf40a25d08c83e2ad38b62105ba802`.
[The provenance index](evidence/20261113/provenance.json) binds its tracked Odin and
Python sources, retained receipts and verified offline log hashes. Evidence is
reused without new OAuth requests, reads, writes, credentials or resource changes.
The historical runs used their recorded binaries; this is not one new execution
of every criterion on one rebuilt binary.

| Criterion | Evidence and established result |
|---|---|
| Plan first, isolated exact resources | Native scope validates the dedicated folder and Sheet names, parent relationship, reserved tab and A1:B1. Runner pins the private scope, binary and original run ID before calls; scope/binary changes, symlinks and concurrent state owners are refused. Scope IDs and credential paths are excluded from these receipts. |
| Actual OAuth, Drive and Sheets | [Read-only run](evidence/20261113/live-readonly.json) `c2445683d113dee952e02dcac08337fb`: READ_ONLY_QUALIFIED, six requests/two token exchanges, native verified TLS. Folder/Sheet metadata and reserved cells were read. |
| Actual owned write and cleanup | [Write run](evidence/20261113/live-write-cleanup.json) `c3b1b5e7cf410974fa8907e9e11a2f1a`: COMPLETE. Separate acknowledged write/readback reports Owned; separate cleanup/readback reports Empty. Only the unique two-cell marker pair was changed and cleared; no sharing or notifications were part of the probe. |
| Expiry and reuse | [Controlled-expiry run](evidence/20261113/live-controlled-expiry.json) `617140840d76856589675b41527d1860`: six requests/two exchanges with real OAuth. Only cached expiry metadata was shortened to real UTC+61; cache hit, bounded two-second wait, refresh at the sixty-second safety margin and subsequent reuse passed. Current `probe.odin` matches the retained expiry algorithm hash. |
| Denial and least scope | [Actual scope denial](evidence/20261113/live-scope-denial.json): Drive-metadata-only OAuth scope correctly received403 Forbidden on the dedicated Sheet values GET; no mutation. Current scope tests verify exact Sheets readonly plus Drive metadata readonly by default, with Sheets write selected explicitly for the write plan. |
| Quota classification and admission | `tests/quota_scope_test.odin` verifies strict bounded provider-error classification, quota403 to Rate_Limited/Quota, shared monotonic cooldown admission, concurrent gate observations, targeted Sheets/all policy and exactly one mutation attempt. Its current hash matches [the retained SDK receipt](evidence/20261113/offline-scopes-sdk.json): all27 SDK tests pass under both ASan and TSan, plus a copied standalone consumer. This is deterministic SDK evidence, not deliberate provider quota exhaustion. |
| Provider faults without hidden replay | [Fault matrix](evidence/20261113/offline-faults.json): fourteen native qualification cases under each sanitizer and sixteen runner controls pass. Injected401/403/429/503 retain typed status and bounded redaction;401 invalidates the token cache, failed metadata access starts no mutation, and failures do not secretly retry requests. |
| Serialized token ownership | `tests/token_contract_test.odin`, included in the retained27-test SDK suites, verifies one refresh per client under simultaneous expiry, cancelled/failed refresh ownership, invalidation and ambiguous writes remaining single attempts. No caller borrows a token across replacement. |
| Uncertain-write reconciliation | Native `probe_test.odin` and Python `test_runner.py` verify intent precedes the call; an ambiguous write retains its original ID and cannot be rerun; reconciliation only reads. Matching owned cells permit explicit cleanup; absent cells after ambiguous write remain unknown, and foreign contents are never cleared. Acknowledged write evidence survives later readback or cleanup failure. These are deterministic controls, separate from the acknowledged live write/cleanup. |
| Secrets and boundaries | Retained receipts contain hashes, phases, typed status and effect evidence, not keys, tokens, IDs, contents or provider bodies. Trust roots are loaded before credentials and remain owned through client cleanup; trust failure is typed Not_Sent. No insecure/HTTP/redirect fallback is enabled. |

Quota **handling** is accepted here through the SDK classification, admission and
no-replay controls. Actual OAuth/API behavior is independently established by the
live receipts. A bootstrap Sheet-creation Storage_Quota403 is not used as proof
that the native SDK handled provider throttling. No quota exhaustion, project
quota change or repeated API flood is necessary for this declared acceptance.

Natural approximately one-hour token expiration, key rotation, live429, pagination,
Drive content writes/sharing and deliberate loss of a real write acknowledgement
are additional coverage. They are not relabeled as completed, and their absence
does not negate the explicitly verified controlled-expiry or reconciliation paths.
SES/AWS, public OWA operation and a dirty Mesa application overlay are outside
this Google library qualification.

The retained log bundle contains the exact verified historical SDK, qualification
and runner logs. No tests were rerun for this documentation-only reconciliation.
The run IDs remain immutable; do not reset completed/pending state, replay unknown
writes or repeat valid scratch writes merely to refresh the evidence timestamp.
