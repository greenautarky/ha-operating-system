# ga-rauc-install status file — schema 1 (Odoo #2136)

The host's `ga-rauc-install` writes `ga-rauc-install.status` into ga_manager's data
directory (`/data/ga-rauc-install.status` inside the add-on), replaced atomically.
These files are the SEAM fixtures: `tests/ga_tests/ota_resume` asserts that what the
real installer writes has exactly these keys and types (OTAR-12); ga_manager's reader
tests read the same files.

| key | type | meaning |
|---|---|---|
| schema | int | 1 |
| version, ga_release | string | the accepted request (`ga_release` may be "") |
| phase | string | queued, downloading, retrying, verifying, installing, rebooting, failed |
| bytes, total | int or null | bytes on disk / full size; null when unknown |
| attempt, max_attempts | int | the current fetch attempt and the limit |
| next_retry_at | int or null | epoch seconds of the next attempt while `retrying` |
| error | string | the last failure, "" when none |
| updated | int | epoch seconds of this write |

`rebooting` and `failed` are terminal for one request. A missing file means a host
without this feature (before 1.6.2) — the reader must then keep today's behaviour.

## ga-rauc-install.delta.json — schema 1 (ADR-0056)

Written next to the status file by the same installer; NOT part of the status
file, whose keys are pinned by readers (adding a key there would make every
deployed ga_manager reject it as invalid). A missing file = a host without delta
support. Fixture: `delta-info-fallback.json`; `ota_resume` OTAR-D10 asserts the keys and types.

| key | type | meaning |
|---|---|---|
| schema | int | 1 |
| version, ga_release | string | the accepted request |
| running_release | string | the release the device runs ("" when unreadable) |
| payload | string | `delta` or `full`: what is being / was installed |
| fallback_reason | string | "" when the delta is in use; else why the full bundle is used: `disabled`, `running_release_unknown`, `previously_failed:<reason>`, `no_delta`, `fetch_failed`, `delta_bundle_refused`, `rauc_install_failed`, or the hook's code: `manifest_invalid`, `no_decoder`, `decoder_arch`, `decoder_hash`, `no_memcap`, `no_cache_drop`, `base_unknown`, `base_mismatch`, `decode_failed`, `target_mismatch`, `write_failed` (letters and `_` only: the installer keeps nothing else) |
| updated | int | epoch seconds |
