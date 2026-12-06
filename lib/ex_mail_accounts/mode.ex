defmodule ExMailAccounts.Mode do
  @moduledoc """
  The send-mode ceiling. The app env `config :ex_mail_accounts, max_mode:` (default
  `:sandbox`) is the boot ceiling; `opts[:max_mode]` can only lower it, never raise it.
  The ceiling is `:real` only when the app env is `:real` and `opts[:max_mode]` is absent
  or `:real`; any other value on either side counts as `:sandbox`.
  """
  @doc "The ceiling: `:real` or `:sandbox`."
  @spec max_mode(keyword) :: :real | :sandbox
  def max_mode(opts) do
    requested =
      if is_list(opts) and Keyword.keyword?(opts),
        do: Keyword.get(opts, :max_mode, :real),
        else: :sandbox

    if Application.get_env(:ex_mail_accounts, :max_mode, :sandbox) == :real and
         requested == :real,
       do: :real,
       else: :sandbox
  end
end
