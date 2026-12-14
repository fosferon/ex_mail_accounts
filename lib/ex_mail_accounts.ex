defmodule ExMailAccounts do
  @moduledoc """
  Owner-scoped SMTP sending accounts.

  An owner is `{owner_type, owner_id}`: `owner_type` matches `~r/\\A[a-z][a-z0-9_]{0,63}\\z/`,
  `owner_id` is any term stored via `to_string/1`. Every function takes `opts` last and
  reads `:repo` and `:prefix` from it or from `config :ex_mail_accounts`. A missing repo, a
  bad prefix or non-list opts return `{:error, :invalid}`; nothing here raises on bad input.

  Errors are `{:error, atom}`:

    * `:invalid` – bad input, bad options or a missing repo
    * `:not_found` – no account with that id
    * `:conflict` – a duplicate name, or a second default for the owner
    * `:key_unavailable` – the secret_keeper key cannot be read
    * `:no_credential` – no usable stored password
    * `:decryption_failed` – the stored password could not be decrypted
    * `:no_account` – `deliver/3` found no account for the scope
    * `:inactive` – `deliver/3` through an inactive account
    * `:delivery_failed` – the SMTP send failed (see the delivery row's reason)

  `test/2` can also return `:provider_unsupported`.
  """
  import Ecto.Query

  alias ExMailAccounts.Account

  @type owner :: {String.t(), term}
  @type reason ::
          :invalid
          | :not_found
          | :conflict
          | :key_unavailable
          | :no_credential
          | :decryption_failed
          | :no_account
          | :inactive
          | :delivery_failed

  @doc "Creates an account for `owner`. Unique name per owner; one default per owner."
  @spec create_account(owner, map | keyword, keyword) :: {:ok, Account.t()} | {:error, reason}
  def create_account(owner, attrs, opts \\ [])
  def create_account(_, _, opts) when not is_list(opts), do: {:error, :invalid}

  def create_account(owner, attrs, opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, owner} <- normalize_owner(owner),
         {:ok, attrs} <- normalize_attrs(attrs) do
      %Account{}
      |> Account.put_owner(owner)
      |> Account.changeset(attrs)
      |> write(:insert, repo, rp)
    end
  end

  @doc """
  Updates an account's editable fields. The owner never changes.

  `settings` is merged over the stored settings: a key absent from the update keeps its
  stored value; a key given as `nil` is removed. `settings: %{}` changes nothing.

  Changing the `"host"` setting in the merged result (compared trimmed and
  case-insensitively, including removing it) clears the stored password: the account's own secret_keeper secret is
  deleted and `credential_ref` becomes nil, all in one atomic unit, so a password is never
  sent to a server it was not entered for. Changing `"port"`, `"username"`, `"ssl"` or
  `"tls"` keeps the password (STARTTLS is forced for non-loopback hosts, so those changes
  stay on the same server).

  Any change of host, port, username, ssl or tls (including removing one) resets
  `last_test_at`, `last_test_status` and `last_error` to nil: the old result describes a
  connection that no longer exists. Other fields keep both.
  """
  @spec update_account(String.t(), map | keyword, keyword) ::
          {:ok, Account.t()} | {:error, reason}
  def update_account(id, attrs, opts \\ [])
  def update_account(_, _, opts) when not is_list(opts), do: {:error, :invalid}

  def update_account(id, attrs, opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, attrs} <- normalize_attrs(attrs) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id) do
          changeset = Account.changeset(account, merge_settings(account, attrs))

          cond do
            not changeset.valid? ->
              write(changeset, :update, repo, rp)

            host_changed?(account, changeset) ->
              with :ok <- delete_secret(account, opts) do
                changeset
                |> Ecto.Changeset.change(credential_ref: nil)
                |> reset_last_test()
                |> write(:update, repo, rp)
              end

            connection_changed?(account, changeset) ->
              changeset |> reset_last_test() |> write(:update, repo, rp)

            true ->
              write(changeset, :update, repo, rp)
          end
        end
      end)
    end
  end

  # Settings in an update are merged over the stored ones: a key absent from the update
  # keeps its stored value, a key given as nil is removed. Anything that is not a map is
  # left for the changeset to refuse.
  defp merge_settings(%Account{settings: stored}, %{"settings" => given} = attrs)
       when is_map(given) and not is_struct(given) do
    stored = if is_map(stored), do: stored, else: %{}

    merged =
      Enum.reduce(given, stored, fn
        {k, nil}, acc -> Map.delete(acc, settings_key(k))
        {k, v}, acc -> Map.put(acc, settings_key(k), v)
      end)

    Map.put(attrs, "settings", merged)
  end

  defp merge_settings(_account, attrs), do: attrs

  defp settings_key(k) when is_atom(k) and not is_nil(k), do: Atom.to_string(k)
  defp settings_key(k), do: k

  defp reset_last_test(changeset),
    do:
      Ecto.Changeset.change(changeset, last_test_at: nil, last_test_status: nil, last_error: nil)

  # Only the host can send the credential to someone else's server: with STARTTLS forced
  # for every non-loopback host, a port, username or ssl change stays on the same server.
  defp host_changed?(account, changeset) do
    case settings_change(account, changeset) do
      {old, new} -> host_key(old["host"]) != host_key(new["host"])
      nil -> false
    end
  end

  @connection_keys ~w(port username ssl tls)

  defp connection_changed?(account, changeset) do
    case settings_change(account, changeset) do
      {old, new} -> Enum.any?(@connection_keys, &(Map.get(old, &1) != Map.get(new, &1)))
      nil -> false
    end
  end

  defp settings_change(account, changeset) do
    case Ecto.Changeset.fetch_change(changeset, :settings) do
      {:ok, new} when is_map(new) ->
        {if(is_map(account.settings), do: account.settings, else: %{}), new}

      _ ->
        nil
    end
  end

  defp host_key(host) when is_binary(host), do: host |> String.trim() |> String.downcase()
  defp host_key(_), do: nil

  @doc """
  Makes this account its owner's default: unsets the owner's current default and sets this
  one in one atomic unit (a savepoint inside a caller's transaction, a transaction of its
  own outside one). An inactive account returns `{:error, :inactive}` and changes nothing.
  """
  @spec set_default(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def set_default(id, opts \\ [])
  def set_default(_, opts) when not is_list(opts), do: {:error, :invalid}

  def set_default(id, opts) do
    with {:ok, repo, rp} <- config(opts) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id),
             true <- account.is_active == true || {:error, :inactive} do
          Account
          |> where([a], a.owner_type == ^account.owner_type and a.owner_id == ^account.owner_id)
          |> where([a], a.is_default == true and a.id != ^account.id)
          |> repo.update_all([set: [is_default: false]], rp)

          account
          |> Ecto.Changeset.change(is_default: true)
          |> Account.default_constraint()
          |> write(:update, repo, rp)
        end
      end)
    end
  end

  @doc "Fetches one account by id."
  @spec get_account(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def get_account(id, opts \\ [])
  def get_account(_, opts) when not is_list(opts), do: {:error, :invalid}

  def get_account(id, opts) do
    with {:ok, repo, rp} <- config(opts), do: fetch(repo, rp, id)
  end

  @doc "Lists an owner's accounts, oldest first."
  @spec list_accounts(owner, keyword) :: {:ok, [Account.t()]} | {:error, reason}
  def list_accounts(owner, opts \\ [])
  def list_accounts(_, opts) when not is_list(opts), do: {:error, :invalid}

  def list_accounts(owner, opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, {type, id}} <- normalize_owner(owner) do
      {:ok,
       Account
       |> where([a], a.owner_type == ^type and a.owner_id == ^id)
       |> order_by([a], asc: a.inserted_at, asc: a.id)
       |> repo.all(rp)}
    end
  end

  @doc """
  Deletes an account and its own secret_keeper credential. The secret is found the same way
  as in `clear_password/2`: through `credential_ref` when it points at the account's own
  secret, else by lookup (owner `{"mail_account", id}`, name `"smtp_password"`), so a lost
  ref is recovered. A secret owned by anyone else is never deleted.
  """
  @spec delete_account(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def delete_account(id, opts \\ [])
  def delete_account(_, opts) when not is_list(opts), do: {:error, :invalid}

  def delete_account(id, opts) do
    with {:ok, repo, rp} <- config(opts) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id),
             :ok <- delete_secret(account, opts) do
          delete_row(repo, rp, account)
        end
      end)
    end
  end

  @doc """
  What the account can do: `{:real_capable | :sandbox_capable | :inoperable, cause}`.
  Accepts an account or an id. Computed, never stored; no decrypt, no audit, no network.

  An inactive account is `{:inoperable, :inactive}` (the only inoperable cause for an
  account). Otherwise the first of these that applies makes it `{:sandbox_capable, cause}`:
  `:provider_unsupported`, `:incomplete_settings`, `:no_credential`, `:key_unavailable`,
  `:mode_sandbox`, `:ceiling_sandbox`, `:last_test_failed`. None applying is
  `{:real_capable, nil}`. An unknown id is `{:inoperable, :not_found}`; bad input
  `{:inoperable, :invalid}`. `deliver/3` sends for real only when this says real-capable.
  """
  @spec capability(Account.t() | String.t(), keyword) ::
          {:real_capable | :sandbox_capable | :inoperable, atom | nil}
  defdelegate capability(account_or_id, opts \\ []), to: ExMailAccounts.Capability

  @doc """
  Sends `email` through an account: the one send path.

  `scope` is handed to the resolver (`opts[:resolver]`, else `config :ex_mail_accounts,
  resolver:`, default `ExMailAccounts.Resolver.Default`: `{owner_type, owner_id}` for that
  owner's active default account, `%Account{}` or `{:account, id}` for that account).

  Steps: resolve (none → `{:error, :no_account}`); force From to the account's address,
  with the account's display name, else the caller's From display name (control
  characters stripped, at most 128 characters), else no name; the caller's From address
  is discarded and Reply-To kept; line breaks and tabs in the subject become one space;
  then `capability/2` alone decides the mode. `:inoperable` (an inactive account) →
  `{:error, :inactive}`. `:sandbox_capable` (whatever the cause: sandbox mode, the
  ceiling, a failed last test, no password, an unavailable key, ...) captures the message
  into `mail_deliveries` and returns `{:ok, :captured}`: no password is fetched, no key is
  needed, no network is touched. `:real_capable` fetches the password, sends over SMTP
  (bounded) and returns `{:ok, :sent}` or `{:error, :delivery_failed}`. A
  `:delivery_failed` whose row reason is `"timeout (the message may have been sent)"` may
  mean the message went out: the session was cut off, possibly after the server took it.

  A message must be a `%Swoosh.Email{}` with at least one valid recipient (to, cc or bcc;
  every recipient and Reply-To address must pass the same rule as an account's
  `email_address`: ASCII `local@domain.tld`, a dot-atom local part, domain labels of
  letters, digits and hyphens with no leading or trailing hyphen, at most 254 bytes, so no
  commas, quotes, spaces or IDN domains), at most one Reply-To address,
  and a text or HTML body, else `{:error, :invalid}`. Caller headers are an allowlist:
  `X-*`, `List-*`, `In-Reply-To`, `References`, `Message-ID`, `Auto-Submitted` and
  `Precedence` (any case) with a plain token name and a text value, which is flattened
  like the subject; every other header (From, Sender, Resent-*, Return-Path, Content-*,
  Date, Disposition-Notification-To, ...) is dropped. The message gets a
  `Message-ID` of `<32 random hex@the account's domain>` unless the caller supplied a
  well-formed one (`<left@right>`). Any resolver error, raise or
  unexpected return is `{:error, :no_account}`.

  Every call with a resolvable account or owner writes exactly one `mail_deliveries` row
  (`captured`, `sent`, `failed` or `refused`); a scope that resolves to neither, or bad
  `opts`/repo, writes none. Sandbox rows keep the recipients'
  addresses (no names), the Reply-To address, the subject and the bodies; real and refused
  rows keep no addresses and no body. The row is written from a separate process on its
  own connection, outside any caller transaction, so it survives the caller's rollback. A
  failed or slow (5 s) row write is logged (without content) and never changes the
  result.

  The SMTP send itself runs in the caller's process flow: called inside a transaction,
  it holds that transaction (and its connection) open for up to 30 s.

  Options: `:context` (text label stored on the row), `:max_mode` (can only lower the app
  env ceiling, see `max_mode/1`), `:resolver`, `:repo`, `:prefix`, and the secret_keeper
  storage options (`:key_provider`, `:policy`, `:audit_sink`, `:store`). Telemetry:
  `[:ex_mail_accounts, :deliver]` span with metadata `%{account_id, owner_type, mode,
  status}`. Never raises.
  """
  @spec deliver(Swoosh.Email.t(), term, keyword) ::
          {:ok, :sent | :captured}
          | {:error,
             :no_account
             | :inactive
             | :no_credential
             | :key_unavailable
             | :decryption_failed
             | :invalid
             | :delivery_failed}
  def deliver(email, scope, opts \\ []), do: ExMailAccounts.Deliver.deliver(email, scope, opts)

  @doc """
  An owner's delivery log, newest first. `limit:` default 50, at most 500. Returns
  `{:ok, list}`, or `{:error, :invalid}` for a bad owner, bad opts or a missing repo;
  never raises.
  """
  @spec list_deliveries(owner, keyword) :: {:ok, [ExMailAccounts.Delivery.t()]} | {:error, reason}
  def list_deliveries(owner, opts \\ [])

  def list_deliveries(owner, opts) when is_list(opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, {type, id}} <- normalize_owner(owner) do
      {:ok,
       ExMailAccounts.Delivery
       |> where([d], d.owner_type == ^type and d.owner_id == ^id)
       |> order_by([d], desc: d.inserted_at, desc: d.id)
       |> limit(^deliveries_limit(opts))
       |> repo.all(rp)}
    end
  rescue
    _ -> {:error, :invalid}
  catch
    _, _ -> {:error, :invalid}
  end

  def list_deliveries(_, _), do: {:error, :invalid}

  defp deliveries_limit(opts) do
    case Keyword.get(opts, :limit) do
      n when is_integer(n) and n > 500 -> 500
      n when is_integer(n) and n > 0 -> n
      _ -> 50
    end
  end

  @doc false
  # The owner's active default account, or {:error, :not_found}.
  def default_account(owner, opts) when is_list(opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, {type, id}} <- normalize_owner(owner) do
      Account
      |> where([a], a.owner_type == ^type and a.owner_id == ^id)
      |> where([a], a.is_default == true and a.is_active == true)
      |> limit(1)
      |> repo.one(rp)
      |> case do
        nil -> {:error, :not_found}
        account -> {:ok, account}
      end
    end
  end

  def default_account(_, _), do: {:error, :invalid}

  @doc """
  The send-mode ceiling (`:real | :sandbox`). The app env `max_mode` (default `:sandbox`)
  is the boot ceiling; `opts[:max_mode]` can only lower it: `:real` only when both are
  `:real` (an absent option counts as `:real`).
  """
  @spec max_mode(keyword) :: :real | :sandbox
  defdelegate max_mode(opts \\ []), to: ExMailAccounts.Mode

  @doc """
  Tests the account's SMTP settings by opening a real session (connect, EHLO, STARTTLS or
  SSL per settings, AUTH) and closing it; no message is sent. Records `last_test_at`,
  `last_test_status` (`"ok" | "failed"`) and a redacted `last_error`.

  Returns `{:ok, account}` whenever the test ran, passed or failed (the outcome is in
  `last_test_status`). Returns `{:error, reason}` for bad input, `:not_found`,
  `:provider_unsupported`, `:no_credential`, `:key_unavailable` or `:decryption_failed`;
  when the account exists those also record `"failed"` with a short reason.

  Options besides `:repo`/`:prefix` and the secret_keeper options: `:probe_timeout` (ms,
  default 15 000) and `:connect_to` (`{host, port}` to dial instead of the stored endpoint;
  honoured only when `config :ex_mail_accounts, allow_connect_to: true`, which only the
  test configuration sets, and ignored otherwise).
  """
  @spec test(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason | :provider_unsupported}
  def test(id, opts \\ [])
  def test(_, opts) when not is_list(opts), do: {:error, :invalid}

  def test(id, opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, account} <- fetch(repo, rp, id) do
      case probe_account(account, opts) do
        :ok ->
          record_test(repo, rp, account, "ok", nil)

        {:failed, text} ->
          record_test(repo, rp, account, "failed", text)

        {:refused, reason, text} ->
          with {:ok, _} <- record_test(repo, rp, account, "failed", text),
               do: {:error, reason}
      end
    end
  end

  defp probe_account(%Account{provider: "smtp"} = account, opts) do
    case fetch_password(account, opts) do
      {:ok, password} ->
        probe_opts = [
          timeout: probe_timeout(opts),
          connect_to: Keyword.get(opts, :connect_to)
        ]

        with {:ok, options} <- ExMailAccounts.SMTP.adapter_options(account, password),
             :ok <- ExMailAccounts.SMTP.probe(options, probe_opts) do
          :ok
        else
          {:error, text} -> {:failed, text}
        end

      {:error, :no_credential} ->
        {:refused, :no_credential, "no credential"}

      {:error, :key_unavailable} ->
        {:refused, :key_unavailable, "key unavailable"}

      {:error, :decryption_failed} ->
        {:refused, :decryption_failed, "credential could not be decrypted"}
    end
  rescue
    # Never the exception's message: a raise here can carry settings or the password.
    _ -> {:failed, "the stored settings are incomplete or malformed"}
  end

  defp probe_account(%Account{}, _opts),
    do: {:refused, :provider_unsupported, "provider not supported"}

  defp probe_timeout(opts) do
    case Keyword.get(opts, :probe_timeout) do
      t when is_integer(t) and t > 0 -> t
      _ -> 15_000
    end
  end

  defp record_test(repo, rp, account, status, error) do
    case account |> Account.test_result_changeset(status, error) |> repo.update(rp) do
      {:ok, updated} -> {:ok, updated}
      {:error, _} -> {:error, :invalid}
    end
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  @secret_name "smtp_password"
  @secret_type "smtp.password"
  @secret_owner_type "mail_account"

  @doc """
  Stores the SMTP password in secret_keeper (owner `{"mail_account", id}`, name `"smtp_password"`)
  and records `credential_ref`. Sets again update the same secret. The secret write and the
  account update succeed or fail together.
  """
  @spec set_password(String.t(), String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def set_password(id, password, opts \\ [])
  def set_password(_, _, opts) when not is_list(opts), do: {:error, :invalid}

  def set_password(id, password, opts) do
    with {:ok, repo, rp} <- config(opts),
         :ok <- valid_password(password) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id),
             {:ok, ref} <- upsert_secret(account, password, opts) do
          set_ref(repo, rp, account, ref)
        end
      end)
    end
  end

  @doc "Deletes the account's SMTP password secret and clears `credential_ref`."
  @spec clear_password(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def clear_password(id, opts \\ [])
  def clear_password(_, opts) when not is_list(opts), do: {:error, :invalid}

  def clear_password(id, opts) do
    with {:ok, repo, rp} <- config(opts) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id),
             :ok <- delete_secret(account, opts) do
          set_ref(repo, rp, account, nil)
        end
      end)
    end
  end

  @doc false
  @spec fetch_password(Account.t(), keyword) ::
          {:ok, String.t()} | {:error, :no_credential | :key_unavailable | :decryption_failed}
  def fetch_password(account, opts \\ [])

  def fetch_password(%Account{credential_ref: ref, id: id}, opts)
      when is_binary(ref) and is_list(opts) do
    with {:ok, ^ref} <- owned_ref(id, ref, opts),
         {:ok, value} <- SecretKeeper.fetch(ref, secrets_opts(opts)),
         pw when is_binary(pw) <- SecretKeeper.Value.reveal(value) do
      {:ok, pw}
    else
      {:ok, _other} -> {:error, :no_credential}
      :none -> {:error, :no_credential}
      {:error, reason} -> {:error, map_secret_error(reason, :read)}
      _ -> {:error, :no_credential}
    end
  end

  def fetch_password(_, _), do: {:error, :no_credential}

  # The secret_keeper options this library forwards: storage and key settings only, always
  # as `:system`. The caller's `:actor` (and every other option) stays here: the host
  # authorises who may manage accounts; secret_keeper sees the library acting for itself.
  @secrets_keys [:repo, :prefix, :key_provider, :policy, :audit_sink, :store]

  @doc false
  @spec secrets_opts(term) :: keyword
  def secrets_opts(opts) when is_list(opts) do
    kept = for {k, v} <- opts, k in @secrets_keys, do: {k, v}
    [{:actor, :system} | kept]
  end

  def secrets_opts(_), do: [actor: :system]

  defp valid_password(pw) when is_binary(pw) do
    if byte_size(pw) in 1..1024 and Account.clean_text?(pw), do: :ok, else: {:error, :invalid}
  end

  defp valid_password(_), do: {:error, :invalid}

  defp upsert_secret(%Account{id: id} = account, password, opts) do
    case find_secret(account, opts) do
      {:ok, ref} ->
        SecretKeeper.update(ref, password, secrets_opts(opts)) |> secret_result()

      :none ->
        SecretKeeper.put(
          {@secret_owner_type, id},
          @secret_name,
          @secret_type,
          password,
          secrets_opts(opts)
        )
        |> secret_result()

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_secret(account, opts) do
    case find_secret(account, opts) do
      {:ok, ref} ->
        case SecretKeeper.delete(ref, secrets_opts(opts)) do
          :ok -> :ok
          {:error, :not_found} -> :ok
          {:error, reason} -> {:error, map_secret_error(reason, :write)}
          _ -> {:error, :invalid}
        end

      :none ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The account's own secret: the ref when it is ours, else a lookup (recovers a lost ref).
  defp find_secret(%Account{id: id, credential_ref: ref}, opts) do
    case ref && owned_ref(id, ref, opts) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} -> {:error, map_secret_error(reason, :write)}
      _none_or_unowned -> lookup_secret(id, opts)
    end
  end

  defp lookup_secret(id, opts) do
    case SecretKeeper.lookup(
           {@secret_owner_type, id},
           @secret_name,
           secrets_opts(opts)
         ) do
      {:ok, found} -> {:ok, found}
      {:error, :not_found} -> :none
      {:error, reason} -> {:error, map_secret_error(reason, :write)}
      _ -> {:error, :invalid}
    end
  end

  defp owned_ref(id, ref, opts) do
    case SecretKeeper.describe(ref, secrets_opts(opts)) do
      {:ok, %{owner_type: @secret_owner_type, owner_id: ^id}} -> {:ok, ref}
      {:ok, _other_owner} -> :none
      {:error, :not_found} -> :none
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid}
    end
  end

  defp secret_result({:ok, ref}) when is_binary(ref), do: {:ok, ref}
  defp secret_result({:error, reason}), do: {:error, map_secret_error(reason, :write)}
  defp secret_result(_), do: {:error, :invalid}

  defp map_secret_error(:key_unavailable, _), do: :key_unavailable
  defp map_secret_error(:decryption_failed, _), do: :decryption_failed
  defp map_secret_error(:not_found, :read), do: :no_credential
  defp map_secret_error(:not_found, :write), do: :invalid
  defp map_secret_error(_, _), do: :invalid

  defp set_ref(repo, rp, account, ref) do
    case account |> Account.credential_changeset(ref) |> repo.update(rp) do
      {:ok, updated} -> {:ok, updated}
      {:error, _} -> {:error, :invalid}
    end
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  # Runs `fun` (returning {:ok, _} | {:error, atom}) atomically without ever aborting a
  # caller's transaction: a savepoint inside one, a transaction of its own outside.
  defp atomic(repo, fun) do
    if repo.in_transaction?() do
      repo.query!("SAVEPOINT ex_mail_accounts_atomic")

      try do
        case fun.() do
          {:ok, _} = ok ->
            repo.query!("RELEASE SAVEPOINT ex_mail_accounts_atomic")
            ok

          error ->
            repo.query!("ROLLBACK TO SAVEPOINT ex_mail_accounts_atomic")
            error
        end
      rescue
        e ->
          _ = repo.query("ROLLBACK TO SAVEPOINT ex_mail_accounts_atomic")
          reraise e, __STACKTRACE__
      end
    else
      case repo.transaction(fn ->
             case fun.() do
               {:ok, v} -> v
               {:error, reason} -> repo.rollback(reason)
             end
           end) do
        {:ok, v} -> {:ok, v}
        {:error, reason} when is_atom(reason) -> {:error, reason}
        _ -> {:error, :invalid}
      end
    end
  end

  defp delete_row(repo, rp, account) do
    {:ok, repo.delete!(account, rp)}
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  defp fetch(repo, rp, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case repo.get(Account, uuid, rp) do
          nil -> {:error, :not_found}
          account -> {:ok, account}
        end

      :error ->
        {:error, :not_found}
    end
  end

  # Inside a caller's transaction a unique violation would abort it, so the write runs in a
  # savepoint that is rolled back on failure (same pattern as SecretKeeper.Store.Ecto).
  defp write(changeset, op, repo, rp) do
    if repo.in_transaction?() do
      repo.query!("SAVEPOINT ex_mail_accounts_write")

      try do
        case do_write(changeset, op, repo, rp) do
          {:ok, _} = ok ->
            repo.query!("RELEASE SAVEPOINT ex_mail_accounts_write")
            ok

          error ->
            repo.query!("ROLLBACK TO SAVEPOINT ex_mail_accounts_write")
            error
        end
      rescue
        e ->
          _ = repo.query("ROLLBACK TO SAVEPOINT ex_mail_accounts_write")
          reraise e, __STACKTRACE__
      end
    else
      do_write(changeset, op, repo, rp)
    end
  end

  defp do_write(changeset, op, repo, rp) do
    case apply(repo, op, [changeset, rp]) do
      {:ok, account} -> {:ok, account}
      {:error, %Ecto.Changeset{} = cs} -> {:error, error_reason(cs)}
    end
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  defp error_reason(%Ecto.Changeset{errors: errors}) do
    if Enum.any?(errors, fn {_f, {_m, meta}} -> meta[:constraint] == :unique end),
      do: :conflict,
      else: :invalid
  end

  @doc false
  def repo_config(opts), do: config(opts)

  defp config(opts) do
    repo = Keyword.get(opts, :repo) || Application.get_env(:ex_mail_accounts, :repo)
    prefix = Keyword.get(opts, :prefix, Application.get_env(:ex_mail_accounts, :prefix))

    cond do
      not ecto_repo?(repo) -> {:error, :invalid}
      not valid_prefix?(prefix) -> {:error, :invalid}
      is_nil(prefix) -> {:ok, repo, []}
      true -> {:ok, repo, [prefix: prefix]}
    end
  end

  defp ecto_repo?(repo) when is_atom(repo) and not is_nil(repo),
    do: Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0)

  defp ecto_repo?(_), do: false

  defp valid_prefix?(nil), do: true

  defp valid_prefix?(p),
    do: is_binary(p) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, p)

  @doc false
  def normalize_owner({type, id}) when is_binary(type) do
    with true <- Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, type),
         {:ok, id} <- safe_to_string(id),
         true <- id != "" and Account.clean_text?(id) do
      {:ok, {type, id}}
    else
      _ -> {:error, :invalid}
    end
  end

  def normalize_owner(_), do: {:error, :invalid}

  defp safe_to_string(id) when is_atom(id) and id not in [true, false], do: :error

  defp safe_to_string(id) do
    {:ok, to_string(id)}
  rescue
    _ -> :error
  end

  defp normalize_attrs(attrs) when is_list(attrs) do
    if proper_pairs?(attrs),
      do: normalize_attrs(Map.new(attrs)),
      else: {:error, :invalid}
  end

  defp normalize_attrs(attrs) when is_map(attrs) and not is_struct(attrs) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_atom(k) and not is_nil(k) ->
        {:cont, {:ok, Map.put(acc, Atom.to_string(k), v)}}

      {k, v}, {:ok, acc} when is_binary(k) ->
        {:cont, {:ok, Map.put(acc, k, v)}}

      _, _ ->
        {:halt, {:error, :invalid}}
    end)
  end

  defp normalize_attrs(_), do: {:error, :invalid}

  defp proper_pairs?([]), do: true
  defp proper_pairs?([{_, _} | rest]), do: proper_pairs?(rest)
  defp proper_pairs?(_), do: false
end
