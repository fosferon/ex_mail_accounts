# Changelog

## 0.2.0

First release on Hex.

- Depends on `secret_keeper ~> 0.2` from Hex (the secrets library formerly named `ex_secrets`).
  No API change in this library.

## 0.1.0

First release.

- Owner-scoped SMTP accounts (`mail_accounts`); the SMTP password is stored in `secret_keeper`.
- `deliver/3`: one send path. From is forced to the account's address, Reply-To is kept,
  caller headers are an allowlist, and addresses are ASCII only.
- Sandbox mode, capped by a boot ceiling (`max_mode`); a per-call option can only lower it.
- `capability/2`: `:real_capable`, `:sandbox_capable` or `:inoperable`, with a cause. Only an
  inactive account is inoperable.
- `test/2`: a bounded SMTP session check, recorded on the account.
- `mail_deliveries` log and `list_deliveries/2` (`{:ok, list}`); sandbox rows keep the
  content, real rows do not.
- `update_account/3` merges `settings` (a `nil` key removes it); `set_default/2` moves an
  owner's default atomically.
- `max_mode` is meant to be set at runtime from `MAIL_MAX_MODE`; the SMTP transport itself
  refuses to send unless the app ceiling is `:real`. Real sends never retry.
- secret_keeper is always called as `:system`; a caller's `:actor` is not passed on.
- Pluggable resolver. Telemetry span `[:ex_mail_accounts, :deliver]`.
- TLS forced for every non-loopback host. A change of host deletes the stored password.
- The delivery row is written through the caller's dynamic repo.
