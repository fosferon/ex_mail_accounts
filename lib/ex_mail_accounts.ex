defmodule ExMailAccounts do
  @moduledoc """
  Owner-scoped SMTP sending accounts.

  An owner is `{owner_type, owner_id}`: `owner_type` matches `~r/\\A[a-z][a-z0-9_]{0,63}\\z/`,
  `owner_id` is any term stored via `to_string/1`. Every function takes `opts` last and
  reads `:repo` and `:prefix` from it or from `config :ex_mail_accounts`. A missing repo, a
  bad prefix or non-list opts return `{:error, :invalid}`; nothing here raises on bad input.

  Errors are atoms: `:invalid`, `:not_found`, `:conflict`.
  """
  import Ecto.Query

  alias ExMailAccounts.Account

  @type owner :: {String.t(), term}
  @type reason :: :invalid | :not_found | :conflict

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
