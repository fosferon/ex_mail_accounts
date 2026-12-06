defmodule ExMailAccounts.Resolver do
  @moduledoc """
  Picks the account a `ExMailAccounts.deliver/3` call sends through.

  The host names its module with `config :ex_mail_accounts, resolver: MyResolver` or per
  call with `resolver:`; the default is `ExMailAccounts.Resolver.Default`. `opts` are the
  `deliver/3` opts (`:repo`, `:prefix`, ...). A resolver that raises, or returns anything
  but `{:ok, %ExMailAccounts.Account{}}`, counts as `{:error, :no_account}`.
  """

  alias ExMailAccounts.Account

  @callback resolve(scope :: term, opts :: keyword) :: {:ok, Account.t()} | {:error, atom}
end

defmodule ExMailAccounts.Resolver.Default do
  @moduledoc """
  The default resolver.

    * `{owner_type, owner_id}` – that owner's active default account
    * `%ExMailAccounts.Account{}` or `{:account, id}` – that account, reloaded from the repo
      (active or not: an inactive account is refused later with `:inactive`)

  Anything else, or nothing found, is `{:error, :no_account}`.
  """
  @behaviour ExMailAccounts.Resolver

  alias ExMailAccounts.Account

  @impl true
  def resolve(%Account{id: id}, opts), do: resolve({:account, id}, opts)

  def resolve({:account, id}, opts) do
    case ExMailAccounts.get_account(id, opts) do
      {:ok, account} -> {:ok, account}
      _ -> {:error, :no_account}
    end
  end

  def resolve({_type, _id} = owner, opts) do
    case ExMailAccounts.default_account(owner, opts) do
      {:ok, account} -> {:ok, account}
      _ -> {:error, :no_account}
    end
  end

  def resolve(_scope, _opts), do: {:error, :no_account}
end
