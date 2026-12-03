# google

Odin client for Google Drive and Sheets. The package is `google`. The import path is `shared:google`. Vendor this repository's `src/` directory as that collection package.

## Dependencies

Pin these beside it on the same shared collection:

- `async` v0.12.0 (`59ac0cd6362dd7fe242c316e76bd699df8fe0453`)
- `surf` v0.6.3 (`d38d8c162da95742526b9bd3121a34329e819b6b`)

The library imports `shared:async` and `shared:surf`.

## Use

Fill a `Client`. There is no constructor. Build credentials with `credentials_service_account`, `credentials_service_account_file`, or `credentials_refresh_token`, then set a scope such as `SHEETS_SCOPE` or `DRIVE_SCOPE` (readonly variants end in `_READONLY` or use `DRIVE_METADATA_SCOPE`). Sheet calls are `sheets_*`. Drive calls are `drive_*`.

Publishers: see `docs/releases.md`. Consumers pin the release tag.

## Develop

See `AGENTS.md`.
