defmodule ExMailAccounts do
  @moduledoc """
  Owner-scoped SMTP sending accounts.

  An owner is `{owner_type, owner_id}`: `owner_type` matches `~r/\\A[a-z][a-z0-9_]{0,63}\\z/`,
  `owner_id` is any term stored via `to_string/1`. Every function takes `opts` last and
  reads `:repo` and `:prefix` from it or from `config :ex_mail_accounts`. A missing repo, a
  bad prefix or non-list opts return `{:error, :invalid}`; nothing here raises on bad input.

  Errors are atoms: `:invalid`, `:not_found`, `:conflict`, `:key_unavailable`, `:no_credential`, `:decryption_failed`.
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

  @doc "Updates an account's editable fields. The owner never changes."
  @spec update_account(String.t(), map | keyword, keyword) ::
          {:ok, Account.t()} | {:error, reason}
  def update_account(id, attrs, opts \\ [])
  def update_account(_, _, opts) when not is_list(opts), do: {:error, :invalid}

  def update_account(id, attrs, opts) do
    with {:ok, repo, rp} <- config(opts),
         {:ok, attrs} <- normalize_attrs(attrs),
         {:ok, account} <- fetch(repo, rp, id) do
      account |> Account.changeset(attrs) |> write(:update, repo, rp)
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

  @doc "Deletes an account and its ex_secrets credential (when `credential_ref` is set)."
  @spec delete_account(String.t(), keyword) :: {:ok, Account.t()} | {:error, reason}
  def delete_account(id, opts \\ [])
  def delete_account(_, opts) when not is_list(opts), do: {:error, :invalid}

  def delete_account(id, opts) do
    with {:ok, repo, rp} <- config(opts) do
      atomic(repo, fn ->
        with {:ok, account} <- fetch(repo, rp, id),
             :ok <- delete_credential(account, opts) do
          delete_row(repo, rp, account)
        end
      end)
    end
  end

  @doc """
  What the account can do: `{:real_capable | :sandbox_capable | :inoperable, cause}`.
  Accepts an account or an id. Computed, never stored; no decrypt, no audit, no network.
  """
  @spec capability(Account.t() | String.t(), keyword) ::
          {:real_capable | :sandbox_capable | :inoperable, atom | nil}
  defdelegate capability(account_or_id, opts \\ []), to: ExMailAccounts.Capability

  @doc "The boot ceiling (`:real | :sandbox`) from `opts[:max_mode]` or app env; default `:sandbox`."
  @spec max_mode(keyword) :: :real | :sandbox
  defdelegate max_mode(opts \\ []), to: ExMailAccounts.Mode

  @secret_name "smtp_password"
  @secret_type "smtp.password"
  @secret_owner_type "mail_account"

  @doc """
  Stores the SMTP password in ex_secrets (owner `{"mail_account", id}`, name `"smtp_password"`)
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
         {:ok, value} <- ExSecrets.fetch(ref, opts),
         pw when is_binary(pw) <- ExSecrets.Value.reveal(value) do
      {:ok, pw}
    else
      {:ok, _other} -> {:error, :no_credential}
      :none -> {:error, :no_credential}
      {:error, reason} -> {:error, map_secret_error(reason, :read)}
      _ -> {:error, :no_credential}
    end
  end

  def fetch_password(_, _), do: {:error, :no_credential}

  defp valid_password(pw) when is_binary(pw) do
    if byte_size(pw) in 1..1024 and Account.clean_text?(pw), do: :ok, else: {:error, :invalid}
  end

  defp valid_password(_), do: {:error, :invalid}

  defp upsert_secret(%Account{id: id} = account, password, opts) do
    case find_secret(account, opts) do
      {:ok, ref} ->
        ExSecrets.update(ref, password, opts) |> secret_result()

      :none ->
        ExSecrets.put({@secret_owner_type, id}, @secret_name, @secret_type, password, opts)
        |> secret_result()

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_secret(account, opts) do
    case find_secret(account, opts) do
      {:ok, ref} ->
        case ExSecrets.delete(ref, opts) do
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
    case ExSecrets.lookup({@secret_owner_type, id}, @secret_name, opts) do
      {:ok, found} -> {:ok, found}
      {:error, :not_found} -> :none
      {:error, reason} -> {:error, map_secret_error(reason, :write)}
      _ -> {:error, :invalid}
    end
  end

  defp owned_ref(id, ref, opts) do
    case ExSecrets.describe(ref, opts) do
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

  defp delete_credential(%Account{credential_ref: nil}, _opts), do: :ok

  defp delete_credential(%Account{credential_ref: ref, id: id}, opts) do
    case ExSecrets.describe(ref, opts) do
      {:ok, %{owner_type: "mail_account", owner_id: ^id}} ->
        case ExSecrets.delete(ref, opts) do
          :ok -> :ok
          {:error, :not_found} -> :ok
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _ -> {:error, :invalid}
        end

      {:ok, _other_owner} ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      _ ->
        {:error, :invalid}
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
  # savepoint that is rolled back on failure (same pattern as ExSecrets.Store.Ecto).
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

  defp normalize_owner({type, id}) when is_binary(type) do
    with true <- Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, type),
         {:ok, id} <- safe_to_string(id),
         true <- id != "" and Account.clean_text?(id) do
      {:ok, {type, id}}
    else
      _ -> {:error, :invalid}
    end
  end

  defp normalize_owner(_), do: {:error, :invalid}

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
