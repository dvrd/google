# google

Odin client for Google Drive and Sheets. The package is `google`. The import path is `shared:google`. Vendor this repository's `src/` directory as that collection package.

## Dependencies

Pin these beside it on the same shared collection:

- `async` v0.16.0 (`4bbdff8b5dd78043c86c63a8686aeb7abfe8d6ef`)
- `surf` v0.10.0 (`7b758d812f2b99b02348a4acb047f6faec3ef883`)

The library imports `shared:async` and `shared:surf`.

## Use

Fill a `Client`. There is no constructor. Build credentials with `credentials_service_account`, `credentials_service_account_file`, or `credentials_refresh_token`, then set a scope such as `SHEETS_SCOPE` or `DRIVE_SCOPE` (readonly variants end in `_READONLY` or use `DRIVE_METADATA_SCOPE`). Sheet calls are `sheets_*`. Drive calls are `drive_*`.

An `Error` with kind `.HTTP_Failed` carries surf's `http.cause`, what went wrong on the way, and `http.write_effect`, whether the request may have reached Google. `status` is an `async.HTTP_Status`: compare it with `.Not_Found`, not `404`. It is `.None` when no answer arrived.

Publishers: see `docs/releases.md`. Consumers pin the release tag.

## Develop

See `AGENTS.md`.
