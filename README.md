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

Use a matching Odin compiler and standard library containing native `core:crypto/tls`, `core:crypto/rsa` and `core:encoding/asn1`. Surf still contains a legacy curl helper; its removal is separate work. Google uses Surf's native `execute` path by default.

```odin
import google "shared:google"
```

`Client.execute` accepts a Surf-compatible callback for offline fixtures or host integration. The callback returns an owned Surf response; Google destroys it after decoding. Returned `Document`, `Values`, and download responses have explicit destroy operations. Serialize use of a client and clear its token cache before changing credentials; this package does not add concurrent cache access.

Credential JSON files are limited to 64 KiB before allocation by `files.read_limited`. Failed temporary credential buffers are erased. The JSON decoder uses `core:encoding/json` with single-document, duplicate-key, numeric-range, finite-float and trailing-comma checks. It intentionally does not fall back to permissive JSON5 parsing or application-private helper packages.

## Offline checks

From this package directory, using the supported compiler for your checkout:

```sh
odin check . -no-entry-point -thread-count:1 -warnings-as-errors
odin test tests -thread-count:1 -warnings-as-errors -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 tests/standalone.py --odin /path/to/odin
```

The standalone check copies only the documented package closure into a fresh temporary project, compiles and runs a consumer, then runs the fake-provider regression suite from that copy. It requires no Mesa source, credentials, network calls, or live Google project. The tests cover strict credential/token JSON, file limits, malformed keys, token response ownership and Sheets/Drive fixtures. Use address-sanitized runs where supported; a successful semantic check alone is not runtime certification.
