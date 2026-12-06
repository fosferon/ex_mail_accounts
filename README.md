# ExMailAccounts

Owner-scoped SMTP sending accounts for Elixir and Postgres. One send path, `deliver/3`, that
forces the From address, honours a sandbox that a boot ceiling caps, logs every attempt, and
says whether an account can send for real and, if not, why.

- An account belongs to an owner: `{owner_type, owner_id}`. The SMTP password lives in
  `ex_secrets`, never in the account row.
- Every `deliver/3` call with a resolvable account writes one `mail_deliveries` row.
- Sandbox mode captures the message in the row and sends nothing. A config ceiling keeps a
  staging host from ever sending for real.
- Capability is computed, never stored.
- Errors are `{:error, atom}`: `:no_account`, `:inactive`, `:no_credential`,
  `:key_unavailable`, `:decryption_failed`, `:invalid`, `:not_found`, `:conflict`,
  `:delivery_failed`, `:provider_unsupported`.
- The password appears in no log line, error, telemetry metadata, delivery row or `inspect`.

Version 0.1.0. Requires Elixir 1.15 or later and PostgreSQL. SMTP only: there is no Graph
provider and no inbound mail.

## Install

The repository is private. Add it, and `ex_secrets`, as git dependencies (fetched over HTTPS):

```elixir
def deps do
  [
    {:ex_mail_accounts, github: "fosferon/ex_mail_accounts", tag: "v0.1.0"},
    {:ex_secrets, github: "fosferon/ex_secrets", tag: "v0.1.0"}
  ]
end
```

The machine running `mix deps.get` needs HTTPS credentials for both repositories (a git
credential helper or a token).

Swoosh needs an HTTP client setting even when you only use SMTP. Add this to the host config,
or configure a client if you use one elsewhere:

```elixir
config :swoosh, :api_client, false
```

Set up `ex_secrets` first (key provider, keyring): see its README. Its `:repo` should be the
same repo as this library's.

## Configure

```elixir
# config/config.exs
config :ex_mail_accounts,
  repo: MyApp.Repo,
  prefix: nil,
  max_mode: :sandbox,
  resolver: ExMailAccounts.Resolver.Default
```

Set the ceiling at runtime, from an environment variable, in `config/runtime.exs`:

```elixir
# config/runtime.exs
config :ex_mail_accounts, max_mode: if(System.get_env("MAIL_MAX_MODE") == "real", do: :real, else: :sandbox)
```

- `repo`: the Ecto repo. Required. A missing repo gives `{:error, :invalid}`.
- `prefix`: a schema name, for a tenant schema. Default `nil`.
- `max_mode`: the boot ceiling, `:sandbox` (default) or `:real`. An account sends for real
  only when both its own `send_mode` and the ceiling are real. Only the atom `:real` counts:
  a string `"real"` in config stays sandbox.
- `resolver`: the module that picks the account for a `deliver/3` scope. Default
  `ExMailAccounts.Resolver.Default`.

Never decide `max_mode` per `MIX_ENV`. A staging host builds a release with `MIX_ENV=prod`
too, so anything in a compile-time config for prod reaches staging. Set `MAIL_MAX_MODE=real`
only in the production host's environment; everywhere else the ceiling stays `:sandbox`, so
even an account switched to `real` only captures messages.

Every function takes `opts` last. `:repo`, `:prefix`, `:resolver` and `:max_mode` can be
overridden per call. A per-call `:max_mode` can only lower the ceiling: `max_mode: :real`
never raises a `:sandbox` config.

## Create the tables

Call both migrations from one host migration, `ExSecrets.Migration` first. Both are safe to
run twice.

```elixir
defmodule MyApp.Repo.Migrations.AddMailAccounts do
  use Ecto.Migration

  def up do
    ExSecrets.Migration.up()
    ExMailAccounts.Migration.up()
  end

  def down do
    ExMailAccounts.Migration.down()
    ExSecrets.Migration.down()
  end
end
```

For a tenant schema, pass `prefix: "tenant_schema"` to both `up/1` and `down/1`, and set
`prefix` in the config of both libraries.

This creates `mail_accounts` and `mail_deliveries`. There is no foreign key to any host table.

## Accounts

```elixir
owner = {"site", 3}

{:ok, account} =
  ExMailAccounts.create_account(owner, %{
    name: "main",
    email_address: "info@example.com",
    display_name: "Example Shop",
    is_default: true,
    send_mode: "sandbox",
    settings: %{
      "host" => "smtp.example.com",
      "port" => 587,
      "ssl" => false,
      "tls" => "always",
      "username" => "info@example.com"
    }
  })

{:ok, account} = ExMailAccounts.update_account(account.id, %{display_name: "Example"})
{:ok, ^account} = ExMailAccounts.get_account(account.id)
{:ok, [^account]} = ExMailAccounts.list_accounts(owner)
{:ok, _} = ExMailAccounts.delete_account(account.id)
```

An owner is `{owner_type, owner_id}`. `owner_type` matches `[a-z][a-z0-9_]{0,63}`; `owner_id` is
any term, stored as text.

- The name is unique per owner. One account per owner can be the default; a second default
  returns `{:error, :conflict}`. `set_default(account_id)` moves the default: it unsets the
  owner's current default and sets this one atomically. An inactive account cannot
  become the default (`{:error, :inactive}`; the current default stays).
- `send_mode` is `"sandbox"` (default) or `"real"`. `provider` is `"smtp"`; `"graph"` is
  reserved and such an account only captures.
- `settings` keys: `"host"`, `"port"`, `"ssl"` (implicit TLS), `"tls"`
  (`"always" | "never" | "if_available"`, STARTTLS) and `"username"`. Other keys are refused.
- `email_address` is ASCII `local@domain.tld`, at most 254 bytes: a dot-atom local part (no
  leading, trailing or doubled dots) and domain labels of letters, digits and hyphens (no
  leading or trailing hyphen), with at least one dot. IDN domains are refused. Recipients and
  Reply-To follow the same rule.
- `delete_account/2` also deletes the stored password.

`update_account/3` merges `settings` over the stored ones: a key you leave out keeps its
value, a key given as `nil` is removed. `settings: %{"port" => 2525}` changes only the port.

Use `update_account/3` to edit connection settings, not a changeset written straight to the
repo: it also clears the password and the last test result when they no longer apply.

## Password

```elixir
{:ok, account} = ExMailAccounts.set_password(account.id, "app-specific-password")
{:ok, account} = ExMailAccounts.clear_password(account.id)
```

`set_password/3` writes the secret to `ex_secrets` (owner `{"mail_account", id}`, name
`"smtp_password"`) and stores its id in `credential_ref`. Both happen in one transaction when
`ex_secrets` and this library use the same repo. A second call replaces the password.

A change of `"host"` through `update_account/3` deletes the stored password, so a password is
never sent to a server it was not entered for. A change of port, username, `ssl` or `tls` keeps
it. Any change of host, port, username, `ssl` or `tls` also resets the last test result.

TLS is forced for any host that is not loopback (`127.0.0.0/8`, `::1`, `localhost`). Without
`ssl`, such a host is always dialled with STARTTLS required, whatever `"tls"` says. `"never"`
and `"if_available"` take effect only on loopback, for a local relay or a mail catcher.

## Capability

```elixir
ExMailAccounts.capability(account)
#=> {:real_capable, nil}
#=> {:sandbox_capable, :ceiling_sandbox}
#=> {:inoperable, :inactive}
```

It accepts an account or an id. It decrypts nothing, writes no audit row and touches no
network.

| Result | Meaning |
| --- | --- |
| `{:real_capable, nil}` | `deliver/3` sends over SMTP. |
| `{:sandbox_capable, cause}` | `deliver/3` captures the message into `mail_deliveries`. `cause` says why. |
| `{:inoperable, :inactive}` | The account is switched off. `deliver/3` returns `{:error, :inactive}`. |

Only `:inactive` is inoperable. Every other blocker means the message is captured, not lost.
The first cause that applies wins, in this order:

1. `:provider_unsupported`: the provider is not `"smtp"`.
2. `:incomplete_settings`: no host, no integer port or no username.
3. `:no_credential`: no usable stored password.
4. `:key_unavailable`: the `ex_secrets` key cannot be read.
5. `:mode_sandbox`: the account's `send_mode` is `"sandbox"`.
6. `:ceiling_sandbox`: the config ceiling (or the per-call `:max_mode`) is `:sandbox`.
7. `:last_test_failed`: the last `test/2` failed.

An unknown id gives `{:inoperable, :not_found}`; bad input gives `{:inoperable, :invalid}`.

## Send

```elixir
import Swoosh.Email

email =
  new()
  |> to("ann@example.org")
  |> subject("Your order")
  |> text_body("Thank you.")

{:ok, :captured} = ExMailAccounts.deliver(email, {"site", 3}, context: "order 1042")
{:ok, :sent} = ExMailAccounts.deliver(email, {"site", 3})
```

The first call above captures (a sandbox account or a sandbox ceiling); the second sends (a
real-capable account). The scope goes to the resolver. The default resolver takes
`{owner_type, owner_id}` (that owner's active default account), `%ExMailAccounts.Account{}`,
or `{:account, id}`. To pick accounts your own way, implement `ExMailAccounts.Resolver`:

```elixir
defmodule MyApp.MailResolver do
  @behaviour ExMailAccounts.Resolver

  def resolve({:site, id}, opts),
    do: ExMailAccounts.Resolver.Default.resolve({"site", id}, opts)

  def resolve(scope, opts), do: ExMailAccounts.Resolver.Default.resolve(scope, opts)
end
```

What `deliver/3` does:

- The From address is always the account's address. The name is the account's display name,
  else the caller's From name, else none. The caller's From address is dropped.
- Reply-To is kept. At most one Reply-To address: two or more give `{:error, :invalid}`.
- Recipients and Reply-To must be ASCII `local@domain.tld`; IDN domains are refused with
  `{:error, :invalid}`. At least one recipient and a text or HTML body are required.
- Caller headers are an allowlist: `X-*`, `List-*`, `In-Reply-To`, `References`, `Message-ID`,
  `Auto-Submitted` and `Precedence`. Every other header is dropped. The message gets a
  `Message-ID` on the account's domain unless the caller sent a well-formed one.
- `capability/2` alone decides the mode. Real-capable sends over SMTP, bounded at 30 seconds.
  Sandbox-capable captures. Inoperable returns `{:error, :inactive}`.
- No account found returns `{:error, :no_account}`. When the scope is not an owner either (an
  atom, say), no row is written. Otherwise every outcome writes one row: `captured`, `sent`,
  `failed` or `refused`; an owner with no usable account gets a `refused` row.
- An SMTP failure is `{:error, :delivery_failed}`. The row's reason is short and redacted. A
  reason of `"timeout (the message may have been sent)"` means exactly that: the session was
  cut off, possibly after the server took the message.
- Sandbox rows keep the addresses (no names), the subject and the bodies. Real and refused rows
  keep the subject and the recipient count only.
- `deliver/3` never raises on bad input. Telemetry: a `[:ex_mail_accounts, :deliver]` span with
  metadata `account_id`, `owner_type`, `mode` and `status`.

Read the log with `list_deliveries/2`, newest first (`limit:` default 50, at most 500). It
returns `{:ok, list}`, or `{:error, :invalid}` for a bad owner, bad options or a missing repo:

```elixir
{:ok, [%ExMailAccounts.Delivery{status: "captured"} | _]} =
  ExMailAccounts.list_deliveries({"site", 3})
```

## Test a connection

```elixir
{:ok, account} = ExMailAccounts.test(account.id)
account.last_test_status
#=> "ok" or "failed"
```

This opens a real session (connect, EHLO, STARTTLS or SSL, AUTH) and closes it. No message is
sent. The result is stored in `last_test_at`, `last_test_status` and `last_error` (a short
redacted text). A failed test makes the account `{:sandbox_capable, :last_test_failed}` until
a test passes or the connection settings change. A mismatch such as port 465 without `ssl`
fails within the probe timeout (15 seconds by default) and says so in `last_error`.

`{:ok, account}` means the test ran, passed or failed. `{:error, reason}` is for bad input,
`:not_found`, `:provider_unsupported`, `:no_credential`, `:key_unavailable` or
`:decryption_failed`.

## Example: Zoho Mail

```elixir
{:ok, account} =
  ExMailAccounts.create_account({"site", 3}, %{
    name: "zoho",
    email_address: "info@example.com",
    display_name: "Example Shop",
    is_default: true,
    send_mode: "real",
    settings: %{
      "host" => "smtp.zoho.com",
      "port" => 465,
      "ssl" => true,
      "username" => "info@example.com"
    }
  })

{:ok, account} = ExMailAccounts.set_password(account.id, "the-app-specific-password")
{:ok, account} = ExMailAccounts.test(account.id)
```

- Host: `smtp.zoho.com` for a personal Zoho account, `smtppro.zoho.com` for an organisation
  account (a paid plan on your own domain). Zoho also runs regional data centres with their
  own host (for example `smtp.zoho.eu`). Check the host in your Zoho Mail settings before you
  use it.
- Port 465 with `"ssl" => true`, or port 587 with `"ssl" => false` and `"tls" => "always"`.
- With two-factor authentication, use an app-specific password, not the login password.
- The username is the full mailbox address.
- The From address must be the mailbox itself or one of its aliases. Zoho rejects anything
  else, and this library forces From to the account's `email_address`.
- In DNS for the sending domain, publish SPF with `include:zohomail.com` and the DKIM record
  Zoho gives you. Without them, receivers may mark the mail as spam.

### Go-live gate

Before you switch an account to `send_mode: "real"` on production, run `test/2` against the
real Zoho host from the production server and confirm `last_test_status` is `"ok"`:

```elixir
{:ok, account} = ExMailAccounts.test(account.id)
"ok" = account.last_test_status
```

This library's tests run against a local server. They do not exercise TLS certificate
verification, SNI or Zoho's wildcard certificate; only a test from the production host,
with its CA bundle and network, does.

## Production checklist

- `MAIL_MAX_MODE=real` is set on the production host only. Staging, CI and developer
  machines leave it unset.
- The host has a system CA bundle (`:public_key.cacerts_get/0` returns certificates).
  Without one every real send and test fails with "no system CA certificates available".
- The `:gen_smtp` logger runs at `:info` or above (its `mimemail` logs To, Cc and Subject at
  debug level).
- `config :ex_secrets, repo:` is the same repo as `config :ex_mail_accounts, repo:`, so the
  password write and `credential_ref` are atomic.
- The go-live gate above passed for each account before it was switched to real.
- Treat `{:ok, :captured}` as not delivered in production: it means the message was only
  recorded. Alert on it, or check `capability/2` before relying on mail going out.
- Alert when `capability/2` returns `{:sandbox_capable, :key_unavailable}`: the ex_secrets key
  cannot be read, and every message is being captured instead of sent.

## Known limits

Read these before sending real mail.

- Sandbox rows hold the full message content: addresses, subject and bodies. Retention and
  purging are the host's job.
- Attachments are not captured on sandbox rows. Path attachments are read only at real-send
  time.
- gen_smtp's `mimemail` logs To, Cc and Subject at debug level. Run the `:gen_smtp` logger at
  `:info` or higher in production.
- The delivery row is written on a separate connection, outside any caller transaction. It
  survives a caller's rollback. In a host's sandboxed tests, a send inside a transaction loses
  its row: you get a warning in the log and nothing else. A full connection pool can lose rows
  the same way; on staging that loses the capture.
- An SMTP send inside a caller transaction holds that transaction, and its connection, open for
  up to 30 seconds.
- The password write and `credential_ref` are atomic only when `ex_secrets` and
  `ex_mail_accounts` use the same repo.
- Each real send fetches the password: it writes one ex_secrets `fetch` audit row and touches
  the secret row. Inside a caller transaction that row stays locked until the transaction
  ends, which includes the SMTP send.
- There is no access-policy layer. This library calls ex_secrets as `:system` and ignores a
  caller's `:actor`; the host's admin decides who may create, edit or delete accounts.
- There is no Graph provider and no inbound mail.

## License

See `LICENSE`.
