defmodule ExMailAccounts.Mode do
  @moduledoc """
  Effective send mode. An account's `send_mode` is capped by the boot ceiling
  (`opts[:max_mode]`, else `config :ex_mail_accounts, max_mode:`, default `:sandbox`).
  Only `:real` on both sides yields `:real`; any other ceiling value counts as `:sandbox`.
  """
  alias ExMailAccounts.Account

  @doc "The ceiling: `:real` or `:sandbox`."
  @spec max_mode(keyword) :: :real | :sandbox
  def max_mode(opts) do
    value =
      if is_list(opts) and Keyword.keyword?(opts) and Keyword.has_key?(opts, :max_mode),
        do: Keyword.get(opts, :max_mode),
        else: Application.get_env(:ex_mail_accounts, :max_mode, :sandbox)

    if value == :real, do: :real, else: :sandbox
  end

  @doc "`:real` only when the account's `send_mode` and the ceiling are both real."
  @spec effective(Account.t(), keyword) :: :real | :sandbox
  def effective(%Account{send_mode: "real"}, opts), do: max_mode(opts)
  def effective(_, _opts), do: :sandbox
end
