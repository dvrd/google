# google

Odin client for Google Drive and Sheets. The package is `google`. The import path is `shared:google`. Vendor this repository's `src/` directory as that collection package.

## Dependencies

Pin these beside it on the same shared collection:

- `async` v0.18.0 (`d73f7b783a1f95622c972c6179093ac9a8953396`)
- `surf` v0.10.1 (`94f943ccd6bc88709a54c204b9d0fe384bc59d28`)

The library imports `shared:async` and `shared:surf`.

## Use

Fill a `Client`. There is no constructor. Build credentials with `credentials_service_account`, `credentials_service_account_file`, or `credentials_refresh_token`, then set a scope such as `SHEETS_SCOPE` or `DRIVE_SCOPE` (readonly variants end in `_READONLY` or use `DRIVE_METADATA_SCOPE`). Sheet calls are `sheets_*`. Drive calls are `drive_*`.

An `Error` with kind `.HTTP_Failed` carries surf's `http.cause`, what went wrong on the way, and `http.write_effect`, whether the request may have reached Google. `status` is an `async.HTTP_Status`: compare it with `.Not_Found`, not `404`. It is `.None` when no answer arrived.

Publishers: see `docs/releases.md`. Consumers pin the release tag.

## Develop

See `AGENTS.md`.
